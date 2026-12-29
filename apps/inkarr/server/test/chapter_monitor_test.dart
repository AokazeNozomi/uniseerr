import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr/inkarr.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'packaging_test_fixtures.dart';
import 'test_support.dart';

const String _fakeExtSha =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

Future<InstalledExtension> _seedApprovedExtension({
  required InkarrDatabase db,
  required Directory extensionsDir,
  String id = 'ext-manga',
  String name = 'Test Manga Ext',
}) async {
  final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
  db.extensions.upsertRepository(
    ExtensionRepository(
      id: 'repo-$id',
      name: 'Repo $id',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://extensions.example/$id/index.json',
      enabled: true,
      createdAt: now,
    ),
  );
  final artifactFile = File(path.join(extensionsDir.path, '$id.aix'));
  await artifactFile.parent.create(recursive: true);
  await artifactFile.writeAsBytes(utf8.encode('fake-artifact-$id'));
  db.extensions.upsertDiscoveredExtension(
    repoId: 'repo-$id',
    entry: DiscoveredExtensionInput(
      id: id,
      ecosystem: ExtensionEcosystem.aidoku,
      name: name,
      version: '1.0.0',
      downloadUrl: 'https://extensions.example/$id/ext.aix',
      sha256: _fakeExtSha,
      languages: const <String>['en'],
      contentRating: 'safe',
    ),
  );
  final actualSha = sha256.convert(await artifactFile.readAsBytes()).toString();
  db.extensions.setInstalledArtifact(
    id: id,
    artifactPath: artifactFile.path,
    sha256: actualSha,
  );
  db.extensions.approveExtension(id, actualSha);
  return db.extensions.getExtension(id)!;
}

String _isoAfter(Duration delta) =>
    formatSqliteUtcTimestamp(fixedTestUtcNow.add(delta));

MangaWorkRecord _seedWork(
  InkarrDatabase db, {
  required String providerId,
  required String externalId,
  String? title,
  bool monitored = false,
  String? nextChapterCheckAt,
  String? lastChapterCheckAt,
  int consecutiveNoUpdateChecks = 0,
  List<String> downloadedChapterIds = const <String>[],
  String? seriesStatus,
  String? relativePath,
}) {
  final work = MangaWorkRecord(
    externalId: externalId,
    providerId: providerId,
    canonicalIds: <String, String>{providerId: externalId},
    title: title ?? 'Work $externalId',
    authors: const <String>['Author A'],
    artists: const <String>[],
    tags: const <String>['action'],
    isAdult: false,
    relativePath: relativePath ?? 'manga/$externalId',
    pageCount: 20,
    chapterCount: 1,
    monitored: monitored,
    seriesStatus: seriesStatus,
    lastChapterCheckAt: lastChapterCheckAt,
    nextChapterCheckAt: nextChapterCheckAt,
    consecutiveNoUpdateChecks: consecutiveNoUpdateChecks,
    downloadedChapterIds: downloadedChapterIds,
    updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
  );
  db.works.upsert(work);
  return work;
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('inkarr_chapter_monitor_');
  });

  group('Inkarr DB migration v4 -> v5', () {
    test('adds monitoring columns to manga_works and translate_requested to fulfillment_requests with safe defaults', () {
      final dbPath = path.join(tempDir.path, 'legacy_v4.db');
      final legacy = SqliteDatabaseManager.open(dbPath);
      try {
        legacy.migrate(
          inkarrMigrations.where((m) => m.version <= 4).toList(growable: false),
        );
        legacy.database
          ..execute(
            'INSERT INTO manga_works ('
            '  external_id, provider_id, canonical_ids_json, title, subtitle, '
            '  authors_json, artists_json, tags_json, language, is_adult, '
            '  relative_path, page_count, chapter_count, updated_at'
            ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);',
            <Object?>[
              'legacy-1',
              'ext-manga',
              '{"ext-manga":"legacy-1"}',
              'Legacy Series',
              null,
              '["Author"]',
              '[]',
              '[]',
              'en',
              0,
              'manga/Legacy Series -ID legacy-1',
              40,
              2,
              '2026-11-01T00:00:00.000000Z',
            ],
          )
          ..execute(
            'INSERT INTO fulfillment_requests ('
            '  remote_request_id, provider_id, external_id, title, requested_by, '
            '  status, progress_percent, stage, is_adult, created_at, updated_at'
            ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);',
            <Object?>[
              'req_legacy',
              'ext-manga',
              'legacy-1',
              'Legacy Series',
              'admin',
              'completed',
              100,
              'completed',
              0,
              '2026-11-01T00:00:00.000000Z',
              '2026-11-01T00:00:00.000000Z',
            ],
          );
      } finally {
        legacy.close();
      }

      final db = InkarrDatabase.open(dbPath, clock: () => fixedTestUtcNow);
      addTearDown(db.close);

      final work = db.works.findByKey('ext-manga', 'legacy-1')!;
      expect(work.monitored, isFalse);
      expect(work.seriesStatus, isNull);
      expect(work.lastChapterCheckAt, isNull);
      expect(work.nextChapterCheckAt, isNull);
      expect(work.consecutiveNoUpdateChecks, 0);
      expect(work.downloadedChapterIds, isEmpty);

      final reqColumns = db.manager.database
          .select('PRAGMA table_info(fulfillment_requests);')
          .map((row) => row['name'] as String)
          .toList();
      expect(reqColumns, contains('translate_requested'));
      final translateRow = db.manager.database.select(
        'SELECT translate_requested FROM fulfillment_requests WHERE remote_request_id = ?;',
        <Object?>['req_legacy'],
      );
      expect(translateRow.first['translate_requested'], 0);

      // Existing FulfillmentRequestRepository.insert still succeeds cleanly.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_after_v5',
          providerId: 'ext-manga',
          externalId: 'legacy-1',
          title: 'Legacy Series',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
          updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );
      expect(db.requests.findById('req_after_v5'), isNotNull);
    });
  });

  group('ChapterMonitorService', () {
    test('defaults opt-in (monitored=false), respects interval=0 disable, and enforces maxWorksPerRun cap', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final extDir = Directory(path.join(tempDir.path, 'ext'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir);

      final checkedIds = <String>[];
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async {
          checkedIds.add(externalId);
          return _itemPayload(
            providerId: 'ext-manga',
            externalId: externalId,
            title: 'Work $externalId',
            chapters: const <Map<String, Object?>>[
              <String, Object?>{
                'chapterId': 'ch-1',
                'sourceOrder': 0,
                'chapterNumber': 1,
              },
            ],
          );
        },
      );

      final unmonitored = _seedWork(
        db,
        providerId: 'ext-manga',
        externalId: 'w-unmon',
      );
      expect(unmonitored.monitored, isFalse);

      for (var i = 1; i <= 4; i++) {
        _seedWork(
          db,
          providerId: 'ext-manga',
          externalId: 'w-$i',
          monitored: true,
          nextChapterCheckAt: _isoAfter(Duration(minutes: -10 + i)),
          downloadedChapterIds: const <String>['ch-1'],
        );
      }

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );

      // Interval 0 disables scheduled due checks.
      db.settings.setMany(const <String, String>{
        'chapterMonitorIntervalDays': '0',
      });
      final disabledSummary = await monitor.checkDueWorks(
        maxWorksPerRun: 2,
        now: fixedTestUtcNow,
      );
      expect(disabledSummary.checked, 0);
      expect(checkedIds, isEmpty);

      // Re-enable at 7 days, enforce drip cap maxWorksPerRun = 2.
      db.settings.setMany(const <String, String>{
        'chapterMonitorIntervalDays': '7',
      });
      final cappedSummary = await monitor.checkDueWorks(
        maxWorksPerRun: 2,
        now: fixedTestUtcNow,
      );
      expect(cappedSummary.checked, 2);
      expect(cappedSummary.enqueued, 0);
      expect(checkedIds, <String>['w-1', 'w-2']);
      expect(checkedIds, isNot(contains('w-unmon')));
    });

    test('applies progressive backoff (7d -> 14d -> 28d -> 30d) and resets on new chapter', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final extDir = Directory(path.join(tempDir.path, 'ext'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir);

      var remoteChapters = const <Map<String, Object?>>[
        <String, Object?>{
          'chapterId': 'ch-1',
          'sourceOrder': 0,
          'chapterNumber': 1,
        },
      ];
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async => _itemPayload(
          providerId: 'ext-manga',
          externalId: externalId,
          title: 'Backoff Series',
          chapters: remoteChapters,
        ),
      );

      _seedWork(
        db,
        providerId: 'ext-manga',
        externalId: 'bk-1',
        monitored: true,
        downloadedChapterIds: const <String>['ch-1'],
      );

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );

      var now = fixedTestUtcNow;
      for (final expectedDays in <int>[14, 28, 30, 30]) {
        await monitor.checkDueWorks(now: now);
        final updated = db.works.findByKey('ext-manga', 'bk-1')!;
        expect(
          updated.nextChapterCheckAt,
          formatSqliteUtcTimestamp(now.add(Duration(days: expectedDays))),
          reason: 'expected ${expectedDays}d backoff',
        );
        now = DateTime.parse(updated.nextChapterCheckAt!).toUtc();
      }

      // Now publish a new chapter and verify reset to base 7d + enqueued job.
      remoteChapters = const <Map<String, Object?>>[
        <String, Object?>{
          'chapterId': 'ch-1',
          'sourceOrder': 0,
          'chapterNumber': 1,
        },
        <String, Object?>{
          'chapterId': 'ch-2',
          'sourceOrder': 1,
          'chapterNumber': 2,
        },
      ];
      final foundSummary = await monitor.checkDueWorks(now: now);
      expect(foundSummary.enqueued, 1);
      final afterNewChapter = db.works.findByKey('ext-manga', 'bk-1')!;
      expect(afterNewChapter.consecutiveNoUpdateChecks, 0);
      expect(
        afterNewChapter.nextChapterCheckAt,
        formatSqliteUtcTimestamp(now.add(const Duration(days: 7))),
      );

      final queuedJobs = db.jobs.listRecent();
      expect(queuedJobs, hasLength(1));
      final payloadRequest =
          queuedJobs.first.payload['request'] as Map<Object?, Object?>;
      final options = payloadRequest['options'] as Map<Object?, Object?>;
      expect(options['chapterIds'], <String>['ch-2']);
    });

    test('auto-unmonitors on completed or cancelled series status', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final extDir = Directory(path.join(tempDir.path, 'ext'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir);

      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async => _itemPayload(
          providerId: 'ext-manga',
          externalId: externalId,
          title: 'Done $externalId',
          metrics: <String, Object?>{
            'status': externalId == 'done-1' ? 'Completed' : 'CANCELLED',
          },
          chapters: const <Map<String, Object?>>[
            <String, Object?>{
              'chapterId': 'ch-1',
              'sourceOrder': 0,
              'chapterNumber': 1,
            },
          ],
        ),
      );

      _seedWork(
        db,
        providerId: 'ext-manga',
        externalId: 'done-1',
        monitored: true,
      );
      _seedWork(
        db,
        providerId: 'ext-manga',
        externalId: 'done-2',
        monitored: true,
      );

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );
      await monitor.checkDueWorks(now: fixedTestUtcNow);

      for (final id in <String>['done-1', 'done-2']) {
        final work = db.works.findByKey('ext-manga', id)!;
        expect(work.monitored, isFalse);
        expect(work.nextChapterCheckAt, isNull);
        expect(work.seriesStatus, isNotNull);
      }
      expect(db.jobs.listRecent(), isEmpty);
    });

    test(
      'dedups against existing on-disk CBZ chapter numbers and active requests',
      () async {
        final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
        addTearDown(db.close);
        final dataDir = Directory(path.join(tempDir.path, 'data'));
        final extDir = Directory(path.join(tempDir.path, 'ext'));
        await _seedApprovedExtension(db: db, extensionsDir: extDir);
        final libService = buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        );

        // Seed an on-disk CBZ for chapter 1 and chapter 2 with empty downloaded_chapters_json (migrated pre-v5 work).
        final src1 = Directory(path.join(tempDir.path, 'src1'))..createSync();
        await File(path.join(src1.path, '0001.jpg')).writeAsBytes(jpegBytes);
        await libService.packageAndRecord(
          CbzPackageRequest(
            providerId: 'ext-manga',
            externalId: 'migrated-1',
            title: 'Migrated Series',
            chapterLabel: 'Ch 1 - Opening',
            chapterNumber: '1',
            isAdult: false,
            isOneshot: false,
            sourceDirectory: src1,
          ),
        );
        final src2 = Directory(path.join(tempDir.path, 'src2'))..createSync();
        await File(path.join(src2.path, '0001.jpg')).writeAsBytes(jpegBytes);
        await libService.packageAndRecord(
          CbzPackageRequest(
            providerId: 'ext-manga',
            externalId: 'migrated-1',
            title: 'Migrated Series',
            chapterLabel: 'Ch 02 - Second',
            chapterNumber: null,
            isAdult: false,
            isOneshot: false,
            sourceDirectory: src2,
          ),
        );
        db.works.updateMonitoringState(
          providerId: 'ext-manga',
          externalId: 'migrated-1',
          monitored: true,
          nextChapterCheckAt: null,
        );

        // Work with an active request should be skipped entirely.
        _seedWork(
          db,
          providerId: 'ext-manga',
          externalId: 'active-1',
          monitored: true,
        );
        final nowStr = formatSqliteUtcTimestamp(fixedTestUtcNow);
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_active',
            providerId: 'ext-manga',
            externalId: 'active-1',
            title: 'Active Work',
            requestedBy: 'admin',
            status: 'downloading',
            progressPercent: 40,
            stage: 'downloading',
            isAdult: false,
            createdAt: nowStr,
            updatedAt: nowStr,
          ),
        );

        final requestedIds = <String>[];
        final fakeRunner = _buildMockRunnerClient(
          onGetItem: (externalId) async {
            requestedIds.add(externalId);
            return _itemPayload(
              providerId: 'ext-manga',
              externalId: externalId,
              title: 'Migrated Series',
              chapters: const <Map<String, Object?>>[
                <String, Object?>{
                  'chapterId': 'old-1',
                  'sourceOrder': 0,
                  'chapterNumber': 1,
                },
                <String, Object?>{
                  'chapterId': 'old-2',
                  'sourceOrder': 1,
                  'chapterNumber': 2,
                },
                <String, Object?>{
                  'chapterId': 'new-3',
                  'sourceOrder': 2,
                  'chapterNumber': 3,
                },
              ],
            );
          },
        );

        final monitor = _buildMonitor(
          db: db,
          dataDir: dataDir,
          extDir: extDir,
          runnerClient: fakeRunner,
          libraryService: libService,
        );
        final summary = await monitor.checkDueWorks(now: fixedTestUtcNow);
        expect(requestedIds, <String>['migrated-1']);
        expect(summary.skipped, 1);
        expect(summary.enqueued, 1);

        final jobRequest =
            db.jobs.listRecent().single.payload['request']
                as Map<Object?, Object?>;
        final options = jobRequest['options'] as Map<Object?, Object?>;
        expect(options['chapterIds'], <String>['new-3']);
      },
    );

    test('ignores Comiket event tags like (C103) and [C99] and uses canonicalIds for extension lookup', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data_comiket'));
      final extDir = Directory(path.join(tempDir.path, 'ext_comiket'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir);
      final libService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );

      final mangaDir = Directory(
        path.join(dataDir.path, 'media', 'manga', 'Comiket Series'),
      )..createSync(recursive: true);
      final minimalCbz = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
      );
      for (final fileName in const <String>[
        '(C99) Comiket Series.cbz',
        '(C103) Comiket Series Ch. 1.cbz',
        '[C100] Comiket Series.cbz',
        '(C103) Comiket Series c05.cbz',
      ]) {
        await File(path.join(mangaDir.path, fileName)).writeAsBytes(minimalCbz);
      }

      db.works.upsert(
        MangaWorkRecord(
          externalId: 'anilist-555',
          providerId: 'ext-manga',
          canonicalIds: const <String, String>{
            'anilist': '555',
            'ext-manga': 'ext-canonical-99',
          },
          title: 'Comiket Series',
          authors: const <String>['Author C'],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/Comiket Series',
          pageCount: 4,
          chapterCount: 4,
          monitored: true,
          updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );

      final queriedIds = <String>[];
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async {
          queriedIds.add(externalId);
          return _itemPayload(
            providerId: 'ext-manga',
            externalId: externalId,
            title: 'Comiket Series',
            chapters: const <Map<String, Object?>>[
              <String, Object?>{
                'chapterId': 'ch-1',
                'sourceOrder': 0,
                'chapterNumber': 1,
              },
              <String, Object?>{
                'chapterId': 'ch-5',
                'sourceOrder': 1,
                'chapterNumber': 5,
              },
              <String, Object?>{
                'chapterId': 'ch-99',
                'sourceOrder': 2,
                'chapterNumber': 99,
              },
              <String, Object?>{
                'chapterId': 'ch-100',
                'sourceOrder': 3,
                'chapterNumber': 100,
              },
              <String, Object?>{
                'chapterId': 'ch-103',
                'sourceOrder': 4,
                'chapterNumber': 103,
              },
            ],
          );
        },
      );

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
        libraryService: libService,
      );
      final summary = await monitor.checkDueWorks(now: fixedTestUtcNow);
      expect(queriedIds, <String>['ext-canonical-99']);
      expect(summary.enqueued, 1);

      final jobRequest =
          db.jobs.listRecent().single.payload['request']
              as Map<Object?, Object?>;
      final options = jobRequest['options'] as Map<Object?, Object?>;
      expect(options['chapterIds'], <String>['ch-99', 'ch-100', 'ch-103']);
    });

    test('triggers 429 circuit breaker (1h min cooldown) and 3-error circuit breaker per extension', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final extDir = Directory(path.join(tempDir.path, 'ext'));
      await _seedApprovedExtension(
        db: db,
        extensionsDir: extDir,
        id: 'ext-429',
      );
      await _seedApprovedExtension(
        db: db,
        extensionsDir: extDir,
        id: 'ext-err',
      );

      final calls = <String>[];
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async {
          calls.add(externalId);
          if (externalId.startsWith('rl-')) {
            return _MockRunnerResponse.raw(
              http.Response(
                jsonEncode(const <String, Object?>{
                  'error': <String, Object?>{
                    'code': 'rate_limited',
                    'message': 'Too many requests',
                  },
                }),
                429,
                headers: const <String, String>{
                  'content-type': 'application/json',
                  'retry-after': '300',
                },
              ),
            );
          }
          return _MockRunnerResponse.raw(
            http.Response(
              jsonEncode(const <String, Object?>{
                'error': <String, Object?>{
                  'code': 'upstream_error',
                  'message': 'Gateway timeout',
                },
              }),
              502,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            ),
          );
        },
      );

      _seedWork(db, providerId: 'ext-429', externalId: 'rl-1', monitored: true);
      _seedWork(db, providerId: 'ext-429', externalId: 'rl-2', monitored: true);
      for (var i = 1; i <= 5; i++) {
        _seedWork(
          db,
          providerId: 'ext-err',
          externalId: 'err-$i',
          monitored: true,
        );
      }

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );
      final summary = await monitor.checkDueWorks(now: fixedTestUtcNow);

      // ext-429 stopped after 1st work; ext-err stopped after 3 consecutive errors.
      expect(calls.where((id) => id.startsWith('rl-')), <String>['rl-1']);
      expect(calls.where((id) => id.startsWith('err-')), <String>[
        'err-1',
        'err-2',
        'err-3',
      ]);
      expect(
        summary.rateLimitedExtensions,
        containsAll(<String>['ext-429', 'ext-err']),
      );
      expect(
        monitor.cooldownUntilFor('ext-429'),
        fixedTestUtcNow.add(const Duration(hours: 1)),
      );
      expect(
        monitor.cooldownUntilFor('ext-err'),
        fixedTestUtcNow.add(const Duration(hours: 1)),
      );

      // Calling again within cooldown skips both extensions completely.
      calls.clear();
      await monitor.checkDueWorks(
        now: fixedTestUtcNow.add(const Duration(minutes: 30)),
      );
      expect(calls, isEmpty);
    });

    test('isolates unexpected per-work errors inside checkDueWorks so remaining works still run (P4-B1)', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data_p4b1'));
      final extDir = Directory(path.join(tempDir.path, 'ext_p4b1'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir);

      // Force a failure inside fulfillmentService.createRequest (after runner
      // getItem succeeds) for boom-1 so it escapes _inspectWork's try/catch.
      db.manager.database.execute(
        'CREATE TRIGGER fail_boom_work '
        'BEFORE INSERT ON fulfillment_requests '
        "WHEN NEW.external_id = 'boom-1' "
        "BEGIN SELECT RAISE(ABORT, 'simulated db error'); END;",
      );

      final checkedIds = <String>[];
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async {
          checkedIds.add(externalId);
          return _itemPayload(
            providerId: 'ext-manga',
            externalId: externalId,
            title: 'Work $externalId',
            chapters: const <Map<String, Object?>>[
              <String, Object?>{
                'chapterId': 'ch-new',
                'sourceOrder': 0,
                'chapterNumber': 1,
              },
            ],
          );
        },
      );

      _seedWork(
        db,
        providerId: 'ext-manga',
        externalId: 'boom-1',
        monitored: true,
        nextChapterCheckAt: _isoAfter(const Duration(minutes: -20)),
      );
      _seedWork(
        db,
        providerId: 'ext-manga',
        externalId: 'ok-2',
        monitored: true,
        nextChapterCheckAt: _isoAfter(const Duration(minutes: -10)),
      );

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );
      final summary = await monitor.checkDueWorks(now: fixedTestUtcNow);
      expect(checkedIds, <String>['boom-1', 'ok-2']);
      expect(summary.skipped, 1);
      expect(summary.checked, 1);
      expect(summary.enqueued, 1);
    });

    test('excludes cooled-down extensions before LIMIT so healthy extensions are not starved (P4-B4)', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data_p4b4'));
      final extDir = Directory(path.join(tempDir.path, 'ext_p4b4'));
      await _seedApprovedExtension(
        db: db,
        extensionsDir: extDir,
        id: 'ext-cool',
      );
      await _seedApprovedExtension(
        db: db,
        extensionsDir: extDir,
        id: 'ext-healthy',
      );

      final calls = <String>[];
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async {
          calls.add(externalId);
          if (externalId.startsWith('cool-')) {
            return _MockRunnerResponse.raw(
              http.Response(
                jsonEncode(const <String, Object?>{
                  'error': <String, Object?>{
                    'code': 'rate_limited',
                    'message': 'Too many requests',
                  },
                }),
                429,
                headers: const <String, String>{
                  'content-type': 'application/json',
                  'retry-after': '3600',
                },
              ),
            );
          }
          return _itemPayload(
            providerId: 'ext-healthy',
            externalId: externalId,
            title: 'Healthy $externalId',
            chapters: const <Map<String, Object?>>[
              <String, Object?>{
                'chapterId': 'ch-1',
                'sourceOrder': 0,
                'chapterNumber': 1,
              },
            ],
          );
        },
      );

      // Cooled-down extension has older timestamps so without pre-LIMIT
      // exclusion it would fill the entire cap=1 window.
      _seedWork(
        db,
        providerId: 'ext-cool',
        externalId: 'cool-1',
        monitored: true,
        nextChapterCheckAt: _isoAfter(const Duration(minutes: -30)),
      );
      _seedWork(
        db,
        providerId: 'ext-cool',
        externalId: 'cool-2',
        monitored: true,
        nextChapterCheckAt: _isoAfter(const Duration(minutes: -20)),
      );
      _seedWork(
        db,
        providerId: 'ext-healthy',
        externalId: 'healthy-1',
        monitored: true,
        nextChapterCheckAt: _isoAfter(const Duration(minutes: -5)),
        downloadedChapterIds: const <String>['ch-1'],
      );

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );

      // First run trips cooldown on ext-cool.
      final firstSummary = await monitor.checkDueWorks(
        maxWorksPerRun: 1,
        now: fixedTestUtcNow,
      );
      expect(firstSummary.rateLimitedExtensions, contains('ext-cool'));
      expect(monitor.cooldownUntilFor('ext-cool'), isNotNull);

      // Verify repository method directly excludes provider IDs before LIMIT.
      final filteredDue = db.works.listDueMonitoredWorks(
        nowIso: formatSqliteUtcTimestamp(fixedTestUtcNow),
        limit: 1,
        excludeProviderIds: const <String>{'ext-cool'},
      );
      expect(filteredDue.map((w) => w.externalId), <String>['healthy-1']);

      // Second run with cap=1 must pick healthy-1 instead of starving behind cool-*.
      calls.clear();
      final secondSummary = await monitor.checkDueWorks(
        maxWorksPerRun: 1,
        now: fixedTestUtcNow.add(const Duration(minutes: 5)),
      );
      expect(calls, <String>['healthy-1']);
      expect(secondSummary.checked, 1);
      expect(secondSummary.rateLimitedExtensions, contains('ext-cool'));
    });

    test('serializes checkDueWorks and checkSingleWork per extension and re-checks cooldown inside gate (P4-B5)', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data_p4b5'));
      final extDir = Directory(path.join(tempDir.path, 'ext_p4b5'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir);

      final firstStarted = Completer<void>();
      final releaseFirst = Completer<void>();
      var inFlight = 0;
      var maxInFlight = 0;
      final calls = <String>[];

      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async {
          calls.add(externalId);
          inFlight += 1;
          if (inFlight > maxInFlight) {
            maxInFlight = inFlight;
          }
          try {
            if (!firstStarted.isCompleted) {
              firstStarted.complete();
              await releaseFirst.future;
            }
            return _MockRunnerResponse.raw(
              http.Response(
                jsonEncode(const <String, Object?>{
                  'error': <String, Object?>{
                    'code': 'rate_limited',
                    'message': 'Too many requests',
                  },
                }),
                429,
                headers: const <String, String>{
                  'content-type': 'application/json',
                  'retry-after': '3600',
                },
              ),
            );
          } finally {
            inFlight -= 1;
          }
        },
      );

      _seedWork(
        db,
        providerId: 'ext-manga',
        externalId: 'due-1',
        monitored: true,
      );
      _seedWork(db, providerId: 'ext-manga', externalId: 'single-1');

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );

      final dueFuture = monitor.checkDueWorks(now: fixedTestUtcNow);
      await firstStarted.future;

      final singleFuture = monitor.checkSingleWork(
        externalId: 'single-1',
        providerId: 'ext-manga',
        now: fixedTestUtcNow,
      );

      // Give microtasks a chance to queue behind the gate without wall-clock sleep.
      await Future<void>.value();
      expect(maxInFlight, 1);

      releaseFirst.complete();
      final results = await Future.wait<Object>(<Future<Object>>[
        dueFuture,
        singleFuture,
      ]);
      final dueSummary = results[0] as ChapterCheckSummary;
      final singleResult = results[1] as ChapterSingleCheckResult;

      expect(maxInFlight, 1);
      expect(calls, <String>['due-1']);
      expect(dueSummary.rateLimitedExtensions, <String>['ext-manga']);
      expect(singleResult.rateLimited, isTrue);
      expect(singleResult.skipped, 1);
      expect(singleResult.reason, 'rate_limited');
    });

    test('honors Retry-After 7200s as 2h cooldown and clamps huge Retry-After values to 24h (P4-B6)', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data_p4b6'));
      final extDir = Directory(path.join(tempDir.path, 'ext_p4b6'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir, id: 'ext-2h');
      await _seedApprovedExtension(
        db: db,
        extensionsDir: extDir,
        id: 'ext-clamp',
      );
      await _seedApprovedExtension(
        db: db,
        extensionsDir: extDir,
        id: 'ext-overflow',
      );

      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async {
          final retryAfter = switch (externalId) {
            'w-2h' => '7200',
            'w-clamp' => '172800',
            _ => '99999999999999999999999999',
          };
          return _MockRunnerResponse.raw(
            http.Response(
              jsonEncode(<String, Object?>{
                'error': <String, Object?>{
                  'code': 'rate_limited',
                  'message': 'Too many requests (retry-after: $retryAfter)',
                },
              }),
              429,
              headers: <String, String>{
                'content-type': 'application/json',
                'retry-after': retryAfter,
              },
            ),
          );
        },
      );

      _seedWork(db, providerId: 'ext-2h', externalId: 'w-2h', monitored: true);
      _seedWork(
        db,
        providerId: 'ext-clamp',
        externalId: 'w-clamp',
        monitored: true,
      );
      _seedWork(
        db,
        providerId: 'ext-overflow',
        externalId: 'w-overflow',
        monitored: true,
      );

      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: fakeRunner,
      );
      await monitor.checkDueWorks(now: fixedTestUtcNow);

      expect(
        monitor.cooldownUntilFor('ext-2h'),
        fixedTestUtcNow.add(const Duration(hours: 2)),
      );
      expect(
        monitor.cooldownUntilFor('ext-clamp'),
        fixedTestUtcNow.add(const Duration(hours: 24)),
      );
      expect(
        monitor.cooldownUntilFor('ext-overflow'),
        fixedTestUtcNow.add(const Duration(hours: 24)),
      );
    });
  });

  group('ExtensionFulfillmentRunner chapterIds subset & autoMonitorManga', () {
    test('downloads only requested chapterIds, merges downloaded_chapters_json, saves series_status, and respects autoMonitorManga', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final extDir = Directory(path.join(tempDir.path, 'ext'));
      final ext = await _seedApprovedExtension(db: db, extensionsDir: extDir);
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      final libService = LibraryService(
        database: db,
        cbzPackager: CbzPackager(
          mangaDirectory: mangaDir,
          doujinshiDirectory: doujinshiDir,
        ),
        libraryScanner: LibraryScanner(
          mangaDirectory: mangaDir,
          doujinshiDirectory: doujinshiDir,
        ),
        komgaNotifier: KomgaNotifier(baseUrl: null, apiKey: null),
        clock: () => fixedTestUtcNow,
      );
      final downloadedChapters = <String>[];
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async => _itemPayload(
          providerId: ext.id,
          externalId: externalId,
          title: 'Subset Series',
          metrics: const <String, Object?>{'status': 'ongoing'},
          chapters: const <Map<String, Object?>>[
            <String, Object?>{
              'chapterId': 'ch-1',
              'sourceOrder': 0,
              'chapterNumber': 1,
              'title': 'One',
            },
            <String, Object?>{
              'chapterId': 'ch-2',
              'sourceOrder': 1,
              'chapterNumber': 2,
              'title': 'Two',
            },
            <String, Object?>{
              'chapterId': 'ch-3',
              'sourceOrder': 2,
              'chapterNumber': 3,
              'title': 'Three',
            },
          ],
        ),
        onGetPages: (chapterId) async {
          downloadedChapters.add(chapterId);
          return <Map<String, Object?>>[
            <String, Object?>{
              'index': 0,
              'base64Data': base64Encode(jpegBytes),
            },
          ];
        },
      );
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: fakeRunner,
        clock: () => fixedTestUtcNow,
      );
      db.settings.setMany(const <String, String>{'autoMonitorManga': 'true'});

      final runner = ExtensionFulfillmentRunner(
        extensionService: extService,
        runnerClient: fakeRunner,
        libraryService: libService,
        downloadGate: ConcurrencyGate(1),
        packageGate: ConcurrencyGate(1),
        maxPageBytes: 1024 * 1024,
        maxPlanEntries: 100,
        maxTotalDownloadBytes: 10 * 1024 * 1024,
        isRequestInactive: (_) => false,
        updateAndNotify: ({
          required String remoteRequestId,
          required String status,
          required double progressPercent,
          required String stage,
          String? message,
          String? error,
          String? libraryExternalId,
          String? downloadClient,
          String? downloadId,
          bool? isAdult,
        }) async {},
        maybeAutoHydrateAniList: ({
          required String providerId,
          required String externalId,
          required List<String> warnings,
        }) async {},
      );

      final workTempDir = Directory(path.join(tempDir.path, 'work_tmp'))
        ..createSync(recursive: true);
      await runner.run(
        remoteRequestId: 'req-subset',
        request: const FulfillmentRequestPayload(
          providerId: 'ext-manga',
          externalId: 'subset-1',
          title: 'Subset Series',
          requestedBy: 'chapter-monitor',
          options: <String, Object?>{
            'chapterIds': <String>['ch-3', 'ch-1'],
          },
        ),
        extension: ext,
        workTempDir: workTempDir,
      );

      // Sorted by sourceOrder.
      expect(downloadedChapters, <String>['ch-1', 'ch-3']);
      final work = db.works.findByKey('ext-manga', 'subset-1')!;
      expect(work.seriesStatus, 'ongoing');
      expect(
        work.downloadedChapterIds,
        containsAll(<String>['ch-1', 'num:1', 'ch-3', 'num:3']),
      );
      expect(work.monitored, isTrue);
      expect(
        work.nextChapterCheckAt,
        formatSqliteUtcTimestamp(fixedTestUtcNow.add(const Duration(days: 7))),
      );
    });

    test('fails closed with TerminalJobError when options.chapterIds is empty, blank-only, or non-list (P4-B2)', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data_p4b2'));
      final extDir = Directory(path.join(tempDir.path, 'ext_p4b2'));
      final ext = await _seedApprovedExtension(db: db, extensionsDir: extDir);
      final libService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );

      var getPagesCalls = 0;
      final fakeRunner = _buildMockRunnerClient(
        onGetItem: (externalId) async => _itemPayload(
          providerId: ext.id,
          externalId: externalId,
          title: 'Do Not Download All',
          chapters: const <Map<String, Object?>>[
            <String, Object?>{
              'chapterId': 'ch-1',
              'sourceOrder': 0,
              'chapterNumber': 1,
            },
          ],
        ),
        onGetPages: (_) async {
          getPagesCalls += 1;
          return const <Map<String, Object?>>[];
        },
      );
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: fakeRunner,
        clock: () => fixedTestUtcNow,
      );
      final runner = ExtensionFulfillmentRunner(
        extensionService: extService,
        runnerClient: fakeRunner,
        libraryService: libService,
        downloadGate: ConcurrencyGate(1),
        packageGate: ConcurrencyGate(1),
        maxPageBytes: 1024 * 1024,
        maxPlanEntries: 100,
        maxTotalDownloadBytes: 10 * 1024 * 1024,
        isRequestInactive: (_) => false,
        updateAndNotify: ({
          required String remoteRequestId,
          required String status,
          required double progressPercent,
          required String stage,
          String? message,
          String? error,
          String? libraryExternalId,
          String? downloadClient,
          String? downloadId,
          bool? isAdult,
        }) async {},
        maybeAutoHydrateAniList: ({
          required String providerId,
          required String externalId,
          required List<String> warnings,
        }) async {},
      );
      final workTempDir = Directory(path.join(tempDir.path, 'work_p4b2'))
        ..createSync(recursive: true);

      for (final badChapterIds in <Object?>[
        const <String>[],
        const <String>['   ', ''],
        'ch-1',
      ]) {
        await expectLater(
          runner.run(
            remoteRequestId: 'req-bad-ch',
            request: FulfillmentRequestPayload(
              providerId: 'ext-manga',
              externalId: 'bad-ch-1',
              title: 'Do Not Download All',
              requestedBy: 'tester',
              options: <String, Object?>{'chapterIds': badChapterIds},
            ),
            extension: ext,
            workTempDir: workTempDir,
          ),
          throwsA(isA<TerminalJobError>()),
          reason: 'Expected TerminalJobError for chapterIds=$badChapterIds',
        );
      }
      expect(getPagesCalls, 0);
    });

    test('monitor-enqueued request resolves canonical extension ID in JobWorker while merging onto work composite key (P4-B1)', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data_p4b1_canon'));
      final extDir = Directory(path.join(tempDir.path, 'ext_p4b1_canon'));
      await _seedApprovedExtension(db: db, extensionsDir: extDir);
      final libService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );

      db.works.upsert(
        MangaWorkRecord(
          externalId: 'anilist-555',
          providerId: 'ext-manga',
          canonicalIds: const <String, String>{
            'anilist': '555',
            'ext-manga': 'ext-canonical-99',
          },
          title: 'Canonical Series',
          authors: const <String>['Author C'],
          artists: const <String>[],
          tags: const <String>['action'],
          isAdult: false,
          relativePath: 'manga/Canonical Series',
          pageCount: 1,
          chapterCount: 1,
          monitored: true,
          downloadedChapterIds: const <String>['ch-1'],
          updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );

      final getItemIds = <String>[];
      final getPagesIds = <String>[];
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.local:8093',
        token: 'test-token',
        httpClient: MockClient((http.Request request) async {
          final pathName = request.url.path;
          if (pathName == '/rpc/v1/artifacts/stage') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final rawBytes = base64Decode(body['base64Bytes'] as String);
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'staged-${body['artifactId']}',
                'sha256': body['expectedSha256'],
                'ecosystem': body['ecosystem'],
                'sizeBytes': rawBytes.length,
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }
          if (pathName.startsWith('/rpc/v1/artifacts/') &&
              request.method == 'DELETE') {
            return http.Response('', 204);
          }
          if (pathName == '/rpc/v1/sessions/item') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final extId = body['externalId'] as String;
            getItemIds.add(extId);
            return http.Response(
              jsonEncode(<String, Object?>{
                'detail': <String, Object?>{
                  'providerId': 'ext-manga',
                  'externalId': extId,
                  'title': 'Canonical Series',
                  'contentRating': 'safe',
                  'metrics': const <String, Object?>{},
                },
                'chapters': const <Map<String, Object?>>[
                  <String, Object?>{
                    'chapterId': 'ch-1',
                    'sourceOrder': 0,
                    'chapterNumber': 1,
                  },
                  <String, Object?>{
                    'chapterId': 'ch-2',
                    'sourceOrder': 1,
                    'chapterNumber': 2,
                  },
                ],
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }
          if (pathName == '/rpc/v1/sessions/pages') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            getPagesIds.add(body['externalId'] as String);
            return http.Response(
              jsonEncode(<String, Object?>{
                'pages': <Map<String, Object?>>[
                  <String, Object?>{
                    'index': 0,
                    'base64Data': base64Encode(jpegBytes),
                  },
                ],
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }
          return http.Response('unhandled', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final extService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: runnerClient,
        clock: () => fixedTestUtcNow,
      );
      final monitor = _buildMonitor(
        db: db,
        dataDir: dataDir,
        extDir: extDir,
        runnerClient: runnerClient,
        libraryService: libService,
      );
      final summary = await monitor.checkDueWorks(now: fixedTestUtcNow);
      expect(summary.enqueued, 1);
      expect(getItemIds, <String>['ext-canonical-99']);

      final queuedRequest =
          db.jobs.listRecent().single.payload['request']
              as Map<Object?, Object?>;
      expect(queuedRequest['externalId'], 'anilist-555');

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        libraryService: libService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        clock: () => fixedTestUtcNow,
      );

      getItemIds.clear();
      getPagesIds.clear();
      expect(await worker.processNextAvailable(now: fixedTestUtcNow), isTrue);
      expect(getItemIds, <String>['ext-canonical-99']);
      expect(getPagesIds, <String>['ext-canonical-99']);

      final updatedWork = db.works.findByKey('ext-manga', 'anilist-555')!;
      expect(
        updatedWork.downloadedChapterIds,
        containsAll(<String>['ch-1', 'ch-2']),
      );
      expect(updatedWork.canonicalIds['anilist'], '555');
      expect(updatedWork.canonicalIds['ext-manga'], 'ext-canonical-99');
      expect(db.works.findByKey('ext-manga', 'ext-canonical-99'), isNull);

      // Also verify untrusted options.resolvedExternalId cannot override DB canonicalIds.
      final nowStr = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_canon_fallback',
          providerId: 'ext-manga',
          externalId: 'anilist-555',
          title: 'Canonical Series',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: nowStr,
          updatedAt: nowStr,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_canon_fallback',
          'request': <String, Object?>{
            'providerId': 'ext-manga',
            'externalId': 'anilist-555',
            'title': 'Canonical Series',
            'requestedBy': 'tester',
            'options': <String, Object?>{
              'chapterIds': <String>['ch-2'],
              'isOneshot': false,
              'resolvedExternalId': 'spoofed-external-id',
            },
          },
        },
      );
      getItemIds.clear();
      getPagesIds.clear();
      expect(await worker.processNextAvailable(now: fixedTestUtcNow), isTrue);
      expect(getItemIds, <String>['ext-canonical-99']);
      expect(getPagesIds, <String>['ext-canonical-99']);
    });
  });

  group('Monitoring HTTP routes security', () {
    test('rejects X-Api-Key with 403 on all 3 monitoring endpoints and allows session auth', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      final config = InkarrConfig(
        configDir: path.join(tempDir.path, 'config'),
        dataDir: path.join(tempDir.path, 'data'),
        mangaDir: path.join(tempDir.path, 'data', 'media', 'manga'),
        doujinshiDir: path.join(tempDir.path, 'data', 'doujinshi'),
        apiKey: 'secret-inkarr-api-key',
      );
      final app = InkarrApp.create(
        config: config,
        database: db,
        clock: () => fixedTestUtcNow,
      );
      addTearDown(app.close);

      _seedWork(db, providerId: 'local', externalId: 'route-work-1');

      final apiKeyHeaders = <String, String>{
        'x-api-key': 'secret-inkarr-api-key',
        'content-type': 'application/json',
      };
      expect(
        (await app.handler(
          shelf.Request(
            'PATCH',
            Uri.parse(
              'http://localhost:8092/api/v1/library/route-work-1/monitoring',
            ),
            headers: apiKeyHeaders,
            body: jsonEncode(const <String, Object?>{'monitored': true}),
          ),
        )).statusCode,
        403,
      );
      expect(
        (await app.handler(
          shelf.Request(
            'POST',
            Uri.parse(
              'http://localhost:8092/api/v1/library/route-work-1/check-updates',
            ),
            headers: apiKeyHeaders,
            body: '{}',
          ),
        )).statusCode,
        403,
      );
      expect(
        (await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8092/api/v1/library/check-updates'),
            headers: apiKeyHeaders,
            body: '{}',
          ),
        )).statusCode,
        403,
      );

      final sessionHeaders = <String, String>{
        ...issueTestSessionHeaders(db),
        'content-type': 'application/json',
      };
      final toggleResp = await app.handler(
        shelf.Request(
          'PATCH',
          Uri.parse(
            'http://localhost:8092/api/v1/library/route-work-1/monitoring',
          ),
          headers: sessionHeaders,
          body: jsonEncode(const <String, Object?>{'monitored': true}),
        ),
      );
      expect(toggleResp.statusCode, 200);
      final toggleJson =
          jsonDecode(await toggleResp.readAsString()) as Map<String, Object?>;
      expect(
        (toggleJson['capabilitiesState'] as Map<String, Object?>)['monitored'],
        isTrue,
      );

      final singleCheckResp = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse(
            'http://localhost:8092/api/v1/library/route-work-1/check-updates',
          ),
          headers: sessionHeaders,
          body: '{}',
        ),
      );
      expect(singleCheckResp.statusCode, 200);

      final dueCheckResp = await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8092/api/v1/library/check-updates'),
          headers: sessionHeaders,
          body: '{}',
        ),
      );
      expect(dueCheckResp.statusCode, 200);
    });
  });
}

ChapterMonitorService _buildMonitor({
  required InkarrDatabase db,
  required Directory dataDir,
  required Directory extDir,
  required RunnerRpcClient runnerClient,
  LibraryService? libraryService,
}) {
  final extService = ExtensionService(
    database: db,
    extensionsDirectory: extDir,
    runnerClient: runnerClient,
    clock: () => fixedTestUtcNow,
  );
  final effectiveLibrary =
      libraryService ??
      buildTestLibraryService(database: db, dataDirectory: dataDir);
  final webhookDispatcher = WebhookDispatcher(
    webhookUrl: null,
    webhookSecret: null,
    instanceId: 'inkarr',
    clock: () => fixedTestUtcNow,
  );
  final aniListClient = AniListClient();
  final coverCache = CoverCacheService(
    coversDirectory: Directory(path.join(dataDir.path, 'covers')),
    fetchRunnerMedia: (_) async => Uint8List(0),
  );
  final fulfillment = FulfillmentService(
    database: db,
    extensionService: extService,
    runnerClient: runnerClient,
    aniListClient: aniListClient,
    coverCacheService: coverCache,
    prowlarrClient: null,
    libraryService: effectiveLibrary,
    metadataHydrator: MetadataHydrator(
      database: db,
      cbzPackager: effectiveLibrary.cbzPackager,
      aniListClient: aniListClient,
      extensionService: extService,
      runnerClient: runnerClient,
      komgaNotifier: effectiveLibrary.komgaNotifier,
      clock: () => fixedTestUtcNow,
    ),
    webhookDispatcher: webhookDispatcher,
    clock: () => fixedTestUtcNow,
  );
  return ChapterMonitorService(
    database: db,
    extensionService: extService,
    runnerClient: runnerClient,
    libraryService: effectiveLibrary,
    fulfillmentService: fulfillment,
    delayBetweenWorks: Duration.zero,
    sleeper: (_) async {},
    clock: () => fixedTestUtcNow,
  );
}

final class _MockRunnerResponse {
  const _MockRunnerResponse.json(this.payload) : rawResponse = null;
  const _MockRunnerResponse.raw(this.rawResponse) : payload = null;

  final Map<String, Object?>? payload;
  final http.Response? rawResponse;
}

_MockRunnerResponse _itemPayload({
  required String providerId,
  required String externalId,
  required String title,
  Map<String, Object?> metrics = const <String, Object?>{},
  List<Map<String, Object?>> chapters = const <Map<String, Object?>>[],
}) => _MockRunnerResponse.json(<String, Object?>{
  'detail': <String, Object?>{
    'providerId': providerId,
    'externalId': externalId,
    'title': title,
    'contentRating': 'safe',
    'metrics': metrics,
  },
  'chapters': chapters,
});

RunnerRpcClient _buildMockRunnerClient({
  required Future<_MockRunnerResponse> Function(String externalId) onGetItem,
  Future<List<Map<String, Object?>>> Function(String chapterId)? onGetPages,
}) {
  return RunnerRpcClient(
    baseUrl: 'http://runner.local:8093',
    token: 'test-token',
    httpClient: MockClient((http.Request request) async {
      final pathName = request.url.path;
      if (pathName == '/rpc/v1/artifacts/stage') {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final rawBytes = base64Decode(body['base64Bytes'] as String);
        return http.Response(
          jsonEncode(<String, Object?>{
            'stagedId': 'staged-${body['artifactId']}',
            'sha256': body['expectedSha256'],
            'ecosystem': body['ecosystem'],
            'sizeBytes': rawBytes.length,
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      if (pathName.startsWith('/rpc/v1/artifacts/') &&
          request.method == 'DELETE') {
        return http.Response('', 204);
      }
      if (pathName == '/rpc/v1/sessions/item') {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final result = await onGetItem(body['externalId'] as String);
        if (result.rawResponse != null) {
          return result.rawResponse!;
        }
        return http.Response(
          jsonEncode(result.payload),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      if (pathName == '/rpc/v1/sessions/pages') {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final pages = onGetPages != null
            ? await onGetPages(body['chapterId'] as String)
            : const <Map<String, Object?>>[];
        return http.Response(
          jsonEncode(<String, Object?>{'pages': pages}),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode(const <String, Object?>{'error': 'unhandled'}),
        404,
        headers: const <String, String>{'content-type': 'application/json'},
      );
    }),
  );
}
