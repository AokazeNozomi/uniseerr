import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:phonarr/src/services/completed_download_importer.dart';
import 'package:phonarr/src/services/runner_download_executor.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'job_worker_fixture.dart';
import 'test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await createPackageTestTempDir('phonarr_fulfill_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('JobWorker fulfillment, cancellation, and cleanup', () {
    test(
      're-stages extension on runner 404 and enforces plan entry and byte caps',
      () async {
        final db = PhonarrDatabase.inMemory();
        addTearDown(db.close);
        final extDir = Directory(path.join(tempDir.path, 'plan_caps_ext'));
        await extDir.create(recursive: true);
        final extFile = File(path.join(extDir.path, 'ext.px'));
        final pxBytes = <int>[10, 20, 30];
        await extFile.writeAsBytes(pxBytes);
        final sha = sha256.convert(pxBytes).toString();
        db.extensions.upsertDiscoveredExtension(
          id: 'ext-audio',
          repoId: 'repo-1',
          name: 'Ext Audio',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/ext.px',
          sha256: sha,
          allowedHosts: const <String>['audio.example.com'],
          jpProxyPolicy: JpProxyPolicy.never,
          contentRating: 'safe',
          capabilities: const <String>['download'],
        );
        db.extensions.setArtifactPath('ext-audio', extFile.path);
        db.extensions.approveExtension('ext-audio', sha);

        var stageCount = 0;
        var fetchCalls = 0;
        var activePlan = <String, Object?>{
          'kind': 'file_tree',
          'files': <Map<String, Object?>>[
            <String, Object?>{
              'relativePath': '01.mp3',
              'url': 'https://audio.example.com/01.mp3',
            },
            <String, Object?>{
              'relativePath': '02.mp3',
              'url': 'https://audio.example.com/02.mp3',
            },
            <String, Object?>{
              'relativePath': '03.mp3',
              'url': 'https://audio.example.com/03.mp3',
            },
          ],
        };

        final harness = JobWorkerHarness.create(
          tempDir: tempDir,
          name: 'plan_caps',
          database: db,
          runnerHttpClient: MockClient((http.Request request) async {
            if (request.url.path == '/rpc/v1/artifacts/stage') {
              stageCount += 1;
              return http.Response(
                jsonEncode(<String, Object?>{
                  'stagedId': 'st-$stageCount',
                  'sha256': sha,
                  'sizeBytes': pxBytes.length,
                }),
                200,
              );
            }
            if (request.url.path == '/rpc/v1/sessions/download_plan') {
              final body = jsonDecode(request.body) as Map<String, Object?>;
              if (body['stagedId'] == 'st-1') {
                return http.Response('{"error":"missing"}', 404);
              }
              return http.Response(jsonEncode(activePlan), 200);
            }
            if (request.url.path == '/rpc/v1/media/stream') {
              fetchCalls += 1;
              final payload = List<int>.filled(6, 7);
              return http.Response.bytes(
                <int>[
                  ...encodeMediaStreamDataFrame(payload),
                  ...encodeMediaStreamEndFrame(payload.length),
                ],
                200,
                headers: <String, String>{
                  'content-type': 'application/octet-stream',
                  'x-media-content-type': 'audio/mpeg',
                  mediaStreamFramingHeader: mediaStreamFramingVersion,
                  mediaStreamContentLengthHeader: '${payload.length}',
                },
              );
            }
            return http.Response('unexpected', 404);
          }),
        );
        final worker = harness.buildWorker(
          maxPlanEntries: 2,
          maxTotalDownloadBytes: 10,
        );

        harness.insertRequest(
          remoteRequestId: 'req_entry_cap',
          providerId: 'ext-audio',
          externalId: 'w1',
          title: 'Too Many Files',
        );
        db.jobs.enqueue(
          jobType: 'fulfill_request',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_entry_cap',
            'request': <String, Object?>{
              'providerId': 'ext-audio',
              'externalId': 'w1',
              'title': 'Too Many Files',
              'requestedBy': 'tester',
            },
          },
          maxAttempts: 10,
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(stageCount, 2);
        expect(fetchCalls, 0);
        final entryCapReq = db.requests.findById('req_entry_cap')!;
        expect(entryCapReq.status, 'failed');
        expect(entryCapReq.error, contains('maximum entry count'));

        activePlan = <String, Object?>{
          'kind': 'file_tree',
          'files': <Map<String, Object?>>[
            <String, Object?>{
              'relativePath': '01.mp3',
              'url': 'https://audio.example.com/01.mp3',
            },
            <String, Object?>{
              'relativePath': '02.mp3',
              'url': 'https://audio.example.com/02.mp3',
            },
          ],
        };
        harness.insertRequest(
          remoteRequestId: 'req_byte_cap',
          providerId: 'ext-audio',
          externalId: 'w2',
          title: 'Too Many Bytes',
        );
        db.jobs.enqueue(
          jobType: 'fulfill_request',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_byte_cap',
            'request': <String, Object?>{
              'providerId': 'ext-audio',
              'externalId': 'w2',
              'title': 'Too Many Bytes',
              'requestedBy': 'tester',
            },
          },
          maxAttempts: 10,
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(fetchCalls, 2);
        final byteCapReq = db.requests.findById('req_byte_cap')!;
        expect(byteCapReq.status, 'failed');
        expect(byteCapReq.error, contains('maximum total download size'));
      },
    );

    test(
      'stops downloading mid-plan when request is cancelled between fetches',
      () async {
        final db = PhonarrDatabase.inMemory();
        addTearDown(db.close);
        final extDir = Directory(path.join(tempDir.path, 'midplan_ext'));
        await extDir.create(recursive: true);
        final extFile = File(path.join(extDir.path, 'ext.px'));
        final pxBytes = <int>[1, 2, 3];
        await extFile.writeAsBytes(pxBytes);
        final sha = sha256.convert(pxBytes).toString();
        db.extensions.upsertDiscoveredExtension(
          id: 'ext-cancel',
          repoId: 'repo-1',
          name: 'Cancel Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/ext.px',
          sha256: sha,
          allowedHosts: const <String>['audio.example.com'],
          jpProxyPolicy: JpProxyPolicy.never,
          contentRating: 'safe',
          capabilities: const <String>['download'],
        );
        db.extensions.setArtifactPath('ext-cancel', extFile.path);
        db.extensions.approveExtension('ext-cancel', sha);

        var fetchCount = 0;
        final harness = JobWorkerHarness.create(
          tempDir: tempDir,
          name: 'midplan',
          database: db,
          runnerHttpClient: MockClient((http.Request request) async {
            if (request.url.path == '/rpc/v1/artifacts/stage') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'stagedId': 'st-cancel',
                  'sha256': sha,
                  'sizeBytes': pxBytes.length,
                }),
                200,
              );
            }
            if (request.url.path == '/rpc/v1/sessions/download_plan') {
              return http.Response(
                jsonEncode(const <String, Object?>{
                  'kind': 'file_tree',
                  'files': <Map<String, Object?>>[
                    <String, Object?>{
                      'relativePath': '01.mp3',
                      'url': 'https://audio.example.com/01.mp3',
                    },
                    <String, Object?>{
                      'relativePath': '02.mp3',
                      'url': 'https://audio.example.com/02.mp3',
                    },
                  ],
                }),
                200,
              );
            }
            if (request.url.path == '/rpc/v1/media/stream') {
              fetchCount += 1;
              db.requests.updateProgress(
                remoteRequestId: 'req_midplan_cancel',
                status: 'cancelled',
                progressPercent: 15,
                stage: 'cancelled',
              );
              return http.Response.bytes(
                <int>[
                  ...encodeMediaStreamDataFrame(const <int>[1, 2, 3]),
                  ...encodeMediaStreamEndFrame(3),
                ],
                200,
                headers: const <String, String>{
                  'content-type': 'application/octet-stream',
                  'x-media-content-type': 'audio/mpeg',
                  mediaStreamFramingHeader: mediaStreamFramingVersion,
                  mediaStreamContentLengthHeader: '3',
                },
              );
            }
            return http.Response('unexpected', 404);
          }),
        );
        final worker = harness.buildWorker();

        harness.insertRequest(
          remoteRequestId: 'req_midplan_cancel',
          providerId: 'ext-cancel',
          externalId: 'w-cancel',
          title: 'Cancel Mid Plan',
        );
        final job = db.jobs.enqueue(
          jobType: 'fulfill_request',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_midplan_cancel',
            'request': <String, Object?>{
              'providerId': 'ext-cancel',
              'externalId': 'w-cancel',
              'title': 'Cancel Mid Plan',
              'requestedBy': 'tester',
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(fetchCount, 1);
        expect(db.requests.findById('req_midplan_cancel')!.status, 'cancelled');
        final savedJob = db.jobs.listRecent().firstWhere((j) => j.id == job.id);
        expect(savedJob.status, 'cancelled');
      },
    );

    test('guards mid-transcode cancellation on import_directory and recovers interrupted jobs', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);

      final retryable = db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{'remoteRequestId': 'r1'},
        maxAttempts: 3,
      );
      final exhausted = db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{'remoteRequestId': 'r2'},
        maxAttempts: 1,
      );
      db.manager.database.execute(
        "UPDATE job_queue SET status = 'running', attempts = 1 WHERE id IN (?, ?);",
        <Object?>[retryable.id, exhausted.id],
      );

      final webhookStatuses = <String>[];
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'recovery',
        database: db,
        webhookUrl: 'http://webhook.local/hook',
        webhookSecret: 'secret',
        webhookHttpClient: MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final status = body['status'] as String;
          webhookStatuses.add(status);
          return http.Response('ok', 200);
        }),
        commandRunner: (executable, arguments) async {
          // Cancel request right inside audio tagging, before atomic promotion.
          db.requests.updateProgress(
            remoteRequestId: 'req_cancel_mid_transcode',
            status: 'cancelled',
            progressPercent: 80,
            stage: 'cancelled',
          );
          if (executable == 'ffmpeg') {
            await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      final sourceDir = Directory(path.join(harness.dataDirectory.path, 'src'));
      await sourceDir.create(recursive: true);
      await File(path.join(sourceDir.path, '01.mp3'))
          .writeAsBytes(<int>[1, 2, 3]);

      final worker = harness.buildWorker(
        pollInterval: const Duration(hours: 1),
      );
      worker.start();
      addTearDown(worker.stop);

      final jobsById = <int, JobRecord>{
        for (final job in db.jobs.listRecent()) job.id: job,
      };
      expect(jobsById[retryable.id]!.status, 'pending');
      expect(jobsById[exhausted.id]!.status, 'failed');
      expect(
        jobsById[exhausted.id]!.lastError,
        'Job interrupted by server restart.',
      );
      db.jobs.cancelForRequest('r1');

      harness.insertRequest(
        remoteRequestId: 'req_cancel_mid_transcode',
        externalId: 'RJ888888',
        title: 'Cancel Mid Transcode',
        status: 'downloading',
        progressPercent: 50,
      );
      final cancelJob = db.jobs.enqueue(
        jobType: 'import_directory',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancel_mid_transcode',
          'sourcePath': 'src',
          'request': <String, Object?>{
            'externalId': 'RJ888888',
            'title': 'Cancel Mid Transcode',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.requests.findById('req_cancel_mid_transcode')!.status,
        'cancelled',
      );
      expect(db.works.findByExternalId('RJ888888'), isNull);
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == cancelJob.id).status,
        'cancelled',
      );
      expect(webhookStatuses, <String>['importing']);
    });

    test('caps in-flight jobs and defers downloading state until gate slot is free', () async {
      final firstGrabStarted = Completer<void>();
      final releaseFirstGrab = Completer<void>();
      var grabCalls = 0;

      final prowlarrClient = ProwlarrClient(
        baseUrl: 'http://prowlarr.local:9696',
        apiKey: 'prowlarr-key',
        httpClient: MockClient((http.Request request) async {
          grabCalls += 1;
          if (grabCalls == 1) {
            firstGrabStarted.complete();
            await releaseFirstGrab.future;
          }
          return http.Response('{}', 200);
        }),
      );
      addTearDown(prowlarrClient.close);

      final harness = JobWorkerHarness.create(tempDir: tempDir, name: 'cap');
      final worker = harness.buildWorker(
        prowlarrClient: prowlarrClient,
        maxConcurrentDownloads: 1,
        maxConcurrentTranscodes: 1,
        maxInFlightJobs: 1,
      );

      for (final id in const <String>['req_cap_1', 'req_cap_2']) {
        harness.insertRequest(
          remoteRequestId: id,
          externalId: 'RJ800001',
          title: id,
        );
        harness.database.jobs.enqueue(
          jobType: 'fulfill_request',
          payload: <String, Object?>{
            'remoteRequestId': id,
            'request': <String, Object?>{
              'externalId': 'RJ800001',
              'title': id,
              'requestedBy': 'tester',
              'releaseOverride': <String, Object?>{
                'guid': 'guid-$id',
                'indexerId': 1,
                'title': id,
                'sizeBytes': 1024,
                'protocol': 'torrent',
              },
            },
          },
        );
      }

      final firstRun = worker.processNextAvailable();
      await firstGrabStarted.future;

      expect(await worker.processNextAvailable(), isFalse);
      expect(grabCalls, 1);
      expect(harness.database.requests.findById('req_cap_2')!.status, 'queued');
      expect(
        harness.database.jobs
            .listRecent()
            .where((job) => job.status == 'pending')
            .toList(),
        hasLength(1),
      );

      releaseFirstGrab.complete();
      expect(await firstRun, isTrue);

      expect(await worker.processNextAvailable(), isTrue);
      expect(grabCalls, 2);
      expect(
        harness.database.requests.findById('req_cap_1')!.status,
        'downloading',
      );
      expect(
        harness.database.requests.findById('req_cap_2')!.status,
        'downloading',
      );
    });

    test('transitions orphaned and already-failed request jobs out of running and cleans .downloads and .staging', () async {
      final harness = JobWorkerHarness.create(tempDir: tempDir, name: 'term');
      final downloadsDir = Directory(
        path.join(harness.dataDirectory.path, '.downloads'),
      );
      final activeDir = Directory(path.join(downloadsDir.path, 'req_active'));
      final staleDir = Directory(path.join(downloadsDir.path, 'req_done'));
      final staleExtractDir = Directory(
        path.join(downloadsDir.path, 'req_missing-extract'),
      );
      final asmrStagingDir = Directory(
        path.join(harness.asmrDirectory.path, '.staging', 'deadbeef01020304'),
      );
      await activeDir.create(recursive: true);
      await staleDir.create(recursive: true);
      await staleExtractDir.create(recursive: true);
      await asmrStagingDir.create(recursive: true);

      harness.insertRequest(
        remoteRequestId: 'req_active',
        providerId: 'local',
        externalId: 'ACTIVE-1',
        status: 'downloading',
        progressPercent: 25,
      );
      harness.insertRequest(
        remoteRequestId: 'req_done',
        providerId: 'local',
        externalId: 'DONE-1',
        status: 'completed',
        progressPercent: 100,
      );
      harness.insertRequest(
        remoteRequestId: 'req_cancelled',
        providerId: 'local',
        externalId: 'CANCEL-1',
        status: 'cancelled',
      );
      harness.insertRequest(
        remoteRequestId: 'req_already_failed',
        providerId: 'local',
        externalId: 'FAIL-1',
        status: 'failed',
        error: 'prior failure',
      );
      harness.insertRequest(
        remoteRequestId: 'req_unauth',
        providerId: 'local',
        externalId: 'UNAUTH-1',
      );

      final worker = harness.buildWorker();

      final removed = await worker.cleanupAbandonedStaging();
      expect(removed, 3);
      expect(await activeDir.exists(), isTrue);
      expect(await staleDir.exists(), isFalse);
      expect(await staleExtractDir.exists(), isFalse);
      expect(await asmrStagingDir.exists(), isFalse);

      final missingJob = harness.database.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_does_not_exist',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'MISSING-1',
            'title': 'Missing',
            'requestedBy': 'tester',
          },
        },
      );
      final failedReqJob = harness.database.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_already_failed',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'FAIL-1',
            'title': 'Already Failed',
            'requestedBy': 'tester',
          },
        },
      );
      final cancelledJob = harness.database.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancelled',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'CANCEL-1',
            'title': 'Cancelled',
            'requestedBy': 'tester',
          },
        },
      );
      final unauthJob = harness.database.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 3,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_unauth',
          'request': <String, Object?>{
            'providerId': 'unapproved-ext',
            'externalId': 'UNAUTH-1',
            'title': 'Unauth',
            'requestedBy': 'tester',
          },
        },
      );

      for (var i = 0; i < 4; i++) {
        expect(await worker.processNextAvailable(), isTrue);
      }

      final jobsById = <int, JobRecord>{
        for (final job in harness.database.jobs.listRecent()) job.id: job,
      };
      expect(jobsById[missingJob.id]!.status, 'cancelled');
      expect(jobsById[failedReqJob.id]!.status, 'failed');
      expect(jobsById[failedReqJob.id]!.lastError, 'prior failure');
      expect(jobsById[cancelledJob.id]!.status, 'cancelled');
      expect(jobsById[unauthJob.id]!.status, 'failed');
      expect(jobsById[unauthJob.id]!.attempts, 1);
      expect(
        harness.database.requests.findById('req_unauth')!.status,
        'failed',
      );
    });

    test('PhonarrApp retains and closes Prowlarr, SABnzbd, and qBittorrent clients', () async {
      final app = PhonarrApp.create(
        config: PhonarrConfig(
          configDir: path.join(tempDir.path, 'app_config'),
          dataDir: path.join(tempDir.path, 'app_data'),
          asmrDir: path.join(tempDir.path, 'app_data', 'asmr'),
          doujinshiDir: path.join(tempDir.path, 'app_data', 'doujinshi'),
          prowlarrUrl: 'http://prowlarr.local:9696',
          prowlarrApiKey: 'p-key',
          sabnzbdUrl: 'http://sab.local:8080',
          sabnzbdApiKey: 's-key',
          qbittorrentUrl: 'http://qb.local:8080',
          qbittorrentUsername: 'admin',
          qbittorrentPassword: 'pw',
        ),
        database: PhonarrDatabase.inMemory(),
      );
      expect(app.prowlarrClient, isNotNull);
      expect(app.sabnzbdClient, isNotNull);
      expect(app.qbittorrentClient, isNotNull);
      await app.close();
    });

    test('cleanupAbandonedStaging preserves live in-flight .staging token and deletes abandoned one', () async {
      final importStarted = Completer<void>();
      final releaseImport = Completer<void>();

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'live_staging',
        commandRunner: (executable, arguments) async {
          if (!importStarted.isCompleted) {
            importStarted.complete();
            await releaseImport.future;
          }
          if (executable == 'ffmpeg') {
            await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
          }
          return ProcessResult(0, 0, '', '');
        },
      );
      final sourceDir = Directory(path.join(tempDir.path, 'live_source'));
      await sourceDir.create(recursive: true);
      await File(path.join(sourceDir.path, '01.flac'))
          .writeAsBytes(<int>[1, 2, 3]);

      final abandonedStagingDir = Directory(
        path.join(harness.asmrDirectory.path, '.staging', 'abandoned00112233'),
      );
      await abandonedStagingDir.create(recursive: true);

      final importFuture = harness.asmrImporter.stageAndPromoteWork(
        AsmrStageRequest(
          externalId: 'RJ55555555',
          workCode: 'RJ55555555',
          title: 'Live Staging Work',
          sourceDirectory: sourceDir,
        ),
      );
      await importStarted.future;

      final activeNames = harness.asmrImporter.activeStagingNames;
      expect(activeNames, hasLength(1));
      final liveStagingDir = Directory(
        path.join(harness.asmrDirectory.path, '.staging', activeNames.single),
      );
      expect(await liveStagingDir.exists(), isTrue);

      final worker = harness.buildWorker();
      final removed = await worker.cleanupAbandonedStaging();
      expect(removed, 1);
      expect(await liveStagingDir.exists(), isTrue);
      expect(await abandonedStagingDir.exists(), isFalse);

      releaseImport.complete();
      final staged = await importFuture;
      expect(await staged.targetDirectory.exists(), isTrue);
      expect(harness.asmrImporter.activeStagingNames, isEmpty);
    });

    test('automatic import defaults lrc_mode to bilingual, normalizes en to en-only, and rejects invalid options.lrcMode', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final submittedModes = <String?>[];
      final keigoSubClient = KeigoSubClient(
        baseUrl: 'http://keigosub.local:8080',
        apiKey: 'ks-key',
        httpClient: MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          submittedModes.add(body['lrc_mode'] as String?);
          return http.Response(
            jsonEncode(const <String, Object?>{'status': 'queued'}),
            202,
          );
        }),
      );
      addTearDown(keigoSubClient.close);

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'lrc_worker',
        database: db,
      );
      final sourceDir = Directory(path.join(harness.dataDirectory.path, 'src'));
      await sourceDir.create(recursive: true);
      await File(path.join(sourceDir.path, '01.flac'))
          .writeAsBytes(<int>[1, 2, 3]);

      final promotionService = LibraryPromotionService(
        database: db,
        asmrImporter: harness.asmrImporter,
        jellyfinNotifier: harness.jellyfinNotifier,
        keigoSubClient: keigoSubClient,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: harness.dataDirectory,
        extensionService: harness.extensionService,
        runnerClient: harness.runnerClient,
        libraryPromotionService: promotionService,
        webhookDispatcher: harness.webhookDispatcher,
        redactor: harness.redactor,
      );

      for (final entry in const <(String, String, Map<String, Object?>)>[
        ('req_lrc_default', 'RJ600001', <String, Object?>{}),
        ('req_lrc_en', 'RJ600002', <String, Object?>{'lrcMode': ' EN '}),
        ('req_lrc_bad', 'RJ600003', <String, Object?>{'lrcMode': 'invalid'}),
      ]) {
        harness.insertRequest(
          remoteRequestId: entry.$1,
          externalId: entry.$2,
          title: entry.$1,
        );
        db.jobs.enqueue(
          jobType: 'import_directory',
          maxAttempts: 1,
          payload: <String, Object?>{
            'remoteRequestId': entry.$1,
            'sourcePath': 'src',
            'request': <String, Object?>{
              'externalId': entry.$2,
              'title': entry.$1,
              'translate': true,
              'requestedBy': 'tester',
              'options': entry.$3,
            },
          },
        );
      }

      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);

      expect(submittedModes, <String?>['bilingual', 'en-only']);
      expect(db.requests.findById('req_lrc_default')!.status, 'completed');
      expect(db.requests.findById('req_lrc_en')!.status, 'completed');
      final badRequest = db.requests.findById('req_lrc_bad')!;
      expect(badRequest.status, 'failed');
      expect(badRequest.error, contains('lrcMode'));
      expect(db.works.findByExternalId('RJ600003'), isNull);
    });

    test('RunnerDownloadExecutor streams multi-chunk binary payloads via /rpc/v1/media/stream and enforces cumulative byte quota', () async {
      final requestedPaths = <String>[];
      final chunkA = <int>[0, 1, 2, 3];
      final chunkB = <int>[4, 5, 6, 7];
      final chunkC = <int>[8, 9, 10, 11];
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient.streaming((request, _) async {
          requestedPaths.add(request.url.path);
          if (request.url.path != '/rpc/v1/media/stream') {
            return http.StreamedResponse(
              Stream<List<int>>.value(utf8.encode('unexpected')),
              404,
            );
          }
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(<List<int>>[
              encodeMediaStreamDataFrame(chunkA),
              encodeMediaStreamDataFrame(chunkB),
              encodeMediaStreamDataFrame(chunkC),
              encodeMediaStreamEndFrame(
                chunkA.length + chunkB.length + chunkC.length,
              ),
            ]),
            200,
            headers: const <String, String>{
              'content-type': 'application/octet-stream',
              'x-media-content-type': 'audio/flac',
              mediaStreamFramingHeader: mediaStreamFramingVersion,
            },
          );
        }),
      );
      addTearDown(runnerClient.close);

      final extension = InstalledExtension(
        id: 'ext-stream',
        repoId: 'repo-1',
        name: 'Stream Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/ext.px',
        sha256: 'abc',
        status: ExtensionStatus.approved,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['download'],
        settings: const <String, Object?>{},
        updatedAt: DateTime.utc(2026, 1, 1).toIso8601String(),
      );

      final destDir = Directory(path.join(tempDir.path, 'stream_downloads'));
      final executor = RunnerDownloadExecutor(
        runnerClient: runnerClient,
        maxDownloadBytes: 100,
        maxPlanEntries: 4,
        maxTotalDownloadBytes: 16,
      );

      final downloaded = await executor.execute(
        remoteRequestId: 'req_stream_ok',
        extension: extension,
        plan: const FileTreeDownloadPlan(
          files: <DownloadTreeFile>[
            DownloadTreeFile(
              relativePath: '01.flac',
              url: 'https://audio.example.com/01.flac',
            ),
          ],
        ),
        destinationDirectory: destDir,
        preferLossless: false,
        isRequestInactive: (_) => false,
      );
      expect(requestedPaths, <String>['/rpc/v1/media/stream']);
      expect(downloaded, hasLength(1));
      expect(await downloaded.single.readAsBytes(), <int>[
        ...chunkA,
        ...chunkB,
        ...chunkC,
      ]);

      // Second file would push cumulative size to 24 bytes (> 16).
      await expectLater(
        executor.execute(
          remoteRequestId: 'req_stream_quota',
          extension: extension,
          plan: const FileTreeDownloadPlan(
            files: <DownloadTreeFile>[
              DownloadTreeFile(
                relativePath: 'first.flac',
                url: 'https://audio.example.com/first.flac',
              ),
              DownloadTreeFile(
                relativePath: 'second.flac',
                url: 'https://audio.example.com/second.flac',
              ),
            ],
          ),
          destinationDirectory: Directory(
            path.join(tempDir.path, 'stream_quota_downloads'),
          ),
          preferLossless: false,
          isRequestInactive: (_) => false,
        ),
        throwsA(
          isA<TerminalJobError>().having(
            (error) => error.message,
            'message',
            contains('maximum total download size'),
          ),
        ),
      );
    });

    test('RunnerDownloadExecutor maps runner HTTP 502 response_size_exceeded to TerminalJobError', () async {
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient.streaming((request, _) async {
          if (request.url.path == '/rpc/v1/media/stream') {
            return http.StreamedResponse(
              Stream<List<int>>.value(
                utf8.encode(
                  jsonEncode(const <String, Object?>{
                    'error': <String, Object?>{
                      'code': 'response_size_exceeded',
                      'message': 'Response exceeded maximum allowed size of 100 bytes.',
                    },
                  }),
                ),
              ),
              502,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('unexpected')),
            404,
          );
        }),
      );
      addTearDown(runnerClient.close);

      final extension = InstalledExtension(
        id: 'ext-overflow',
        repoId: 'repo-1',
        name: 'Overflow Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/ext.px',
        sha256: 'abc',
        status: ExtensionStatus.approved,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['download'],
        settings: const <String, Object?>{},
        updatedAt: DateTime.utc(2026, 1, 1).toIso8601String(),
      );

      final executor = RunnerDownloadExecutor(
        runnerClient: runnerClient,
        maxDownloadBytes: 100,
        maxPlanEntries: 4,
        maxTotalDownloadBytes: 200,
      );

      await expectLater(
        executor.execute(
          remoteRequestId: 'req_runner_502_overflow',
          extension: extension,
          plan: const FileTreeDownloadPlan(
            files: <DownloadTreeFile>[
              DownloadTreeFile(
                relativePath: 'big.flac',
                url: 'https://audio.example.com/big.flac',
              ),
            ],
          ),
          destinationDirectory: Directory(
            path.join(tempDir.path, 'runner_502_overflow'),
          ),
          preferLossless: false,
          isRequestInactive: (_) => false,
        ),
        throwsA(
          isA<TerminalJobError>().having(
            (error) => error.message,
            'message',
            contains('maximum file size'),
          ),
        ),
      );
    });

    test('RunnerDownloadExecutor maps mid-stream 0x01 response_size_exceeded error frame to TerminalJobError without partial files', () async {
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient.streaming((request, _) async {
          if (request.url.path == '/rpc/v1/media/stream') {
            return http.StreamedResponse(
              Stream<List<int>>.fromIterable(<List<int>>[
                encodeMediaStreamDataFrame(List<int>.filled(16, 0x41)),
                encodeMediaStreamErrorFrame(
                  statusCode: 502,
                  code: 'response_size_exceeded',
                  message:
                      'Response exceeded maximum allowed size of 100 bytes.',
                ),
              ]),
              200,
              headers: const <String, String>{
                'content-type': 'application/octet-stream',
                'x-media-content-type': 'audio/flac',
                mediaStreamFramingHeader: mediaStreamFramingVersion,
              },
            );
          }
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('unexpected')),
            404,
          );
        }),
      );
      addTearDown(runnerClient.close);

      final extension = InstalledExtension(
        id: 'ext-midstream-overflow',
        repoId: 'repo-1',
        name: 'Midstream Overflow Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/ext.px',
        sha256: 'abc',
        status: ExtensionStatus.approved,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['download'],
        settings: const <String, Object?>{},
        updatedAt: DateTime.utc(2026, 1, 1).toIso8601String(),
      );

      final destDir = Directory(path.join(tempDir.path, 'midstream_overflow'));
      final executor = RunnerDownloadExecutor(
        runnerClient: runnerClient,
        maxDownloadBytes: 100,
        maxPlanEntries: 4,
        maxTotalDownloadBytes: 200,
      );

      await expectLater(
        executor.execute(
          remoteRequestId: 'req_midstream_overflow',
          extension: extension,
          plan: const FileTreeDownloadPlan(
            files: <DownloadTreeFile>[
              DownloadTreeFile(
                relativePath: 'big.flac',
                url: 'https://audio.example.com/big.flac',
              ),
            ],
          ),
          destinationDirectory: destDir,
          preferLossless: false,
          isRequestInactive: (_) => false,
        ),
        throwsA(
          isA<TerminalJobError>().having(
            (error) => error.message,
            'message',
            contains('maximum file size'),
          ),
        ),
      );
      expect(await File(path.join(destDir.path, 'big.flac')).exists(), isFalse);
      expect(
        destDir.listSync().where((entry) => entry.path.endsWith('.tmp')),
        isEmpty,
      );
    });

    test('resolves requests independently via allowedHosts, search fallback, Prowlarr, cancellation, and actionable error', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final extDir = Directory(path.join(tempDir.path, 'res_phonarr_ext'));
      await extDir.create(recursive: true);
      final extFile = File(path.join(extDir.path, 'dlsite.px'));
      const pxBytes = <int>[1, 2, 3];
      await extFile.writeAsBytes(pxBytes);
      final sha = sha256.convert(pxBytes).toString();

      db.extensions.upsertDiscoveredExtension(
        id: 'ext-dlsite',
        repoId: 'repo-1',
        name: 'DLsite Audio',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/dlsite.px',
        sha256: sha,
        allowedHosts: const <String>['www.dlsite.com', 'audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'nsfw',
        capabilities: const <String>['download'],
      );
      db.extensions.setArtifactPath('ext-dlsite', extFile.path);
      db.extensions.approveExtension('ext-dlsite', sha);

      final searchQueries = <String>[];
      final planExternalIds = <String>[];
      var cancelOnSearch = false;
      var activeCancelId = '';
      var runnerSearchItems = <Map<String, Object?>>[];
      var prowlarrResults = <Map<String, Object?>>[];
      Map<String, Object?>? grabbedRelease;
      List<String>? prowlarrCategories;

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'res_phonarr',
        database: db,
        runnerHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-1',
                'sha256': sha,
                'sizeBytes': pxBytes.length,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/search') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            searchQueries.add(body['query'] as String);
            if (cancelOnSearch) {
              db.requests.updateProgress(
                remoteRequestId: activeCancelId,
                status: 'cancelled',
                progressPercent: 0,
                stage: 'cancelled',
              );
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': runnerSearchItems,
                'hasMore': false,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/download_plan') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            planExternalIds.add(body['externalId'] as String);
            return http.Response(
              jsonEncode(const <String, Object?>{
                'kind': 'file_tree',
                'files': <Map<String, Object?>>[
                  <String, Object?>{
                    'relativePath': '01.flac',
                    'url': 'https://audio.example.com/01.flac',
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/media/stream') {
            final payload = <int>[1, 2, 3, 4];
            return http.Response.bytes(
              <int>[
                ...encodeMediaStreamDataFrame(payload),
                ...encodeMediaStreamEndFrame(payload.length),
              ],
              200,
              headers: <String, String>{
                'content-type': 'application/octet-stream',
                'x-media-content-type': 'audio/flac',
                mediaStreamFramingHeader: mediaStreamFramingVersion,
                mediaStreamContentLengthHeader: '${payload.length}',
              },
            );
          }
          return http.Response('unexpected', 404);
        }),
      );

      final prowlarrClient = ProwlarrClient(
        baseUrl: 'http://prowlarr.local:9696',
        apiKey: 'p-key',
        httpClient: MockClient((http.Request request) async {
          if (request.method == 'GET') {
            prowlarrCategories = request.url.queryParametersAll['categories'];
            return http.Response(jsonEncode(prowlarrResults), 200);
          }
          grabbedRelease = jsonDecode(request.body) as Map<String, Object?>;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(prowlarrClient.close);

      final worker = harness.buildWorker(prowlarrClient: prowlarrClient);

      void enqueueFulfill(String reqId, Map<String, Object?> req) {
        harness.insertRequest(
          remoteRequestId: reqId,
          externalId: req['externalId'] as String,
          title: req['title'] as String,
          providerId: req['providerId'] as String? ?? 'local',
        );
        db.jobs.enqueue(
          jobType: 'fulfill_request',
          maxAttempts: 1,
          payload: <String, Object?>{'remoteRequestId': reqId, 'request': req},
        );
      }

      // (a) sourceUrl subdomain boundary match (maniax.dlsite.com -> www.dlsite.com).
      enqueueFulfill('req_host_ok', <String, Object?>{
        'providerId': 'external-portal',
        'externalId': 'RJ01000010',
        'sourceUrl': 'https://maniax.dlsite.com/work/RJ01000010',
        'title': 'Host Matched Audio',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.requests.findById('req_host_ok')!.status,
        'completed',
        reason: 'error=${db.requests.findById('req_host_ok')!.error}',
      );
      expect(searchQueries, isEmpty);
      expect(planExternalIds.last, 'RJ01000010');

      // (b) notdlsite.com does NOT match dlsite.com; falls through to actionable error.
      runnerSearchItems = <Map<String, Object?>>[
        <String, Object?>{
          'providerId': 'ext-dlsite',
          'externalId': 'unrelated-1',
          'title': 'Completely Different Audio',
          'contentRating': 'safe',
        },
      ];
      prowlarrResults = <Map<String, Object?>>[
        <String, Object?>{
          'guid': 'g-wrong',
          'indexerId': 1,
          'title': 'Unrelated Release',
          'size': 100,
          'protocol': 'usenet',
        },
      ];
      enqueueFulfill('req_host_neg', <String, Object?>{
        'providerId': 'external-portal',
        'externalId': 'EXT-99',
        'sourceUrl': 'https://notdlsite.com/work/99',
        'title': 'Unique Unmatched Audio',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      final negReq = db.requests.findById('req_host_neg')!;
      expect(negReq.status, 'failed');
      expect(
        negReq.error,
        contains(
          'No approved extension or configured Prowlarr indexer could fulfill '
          '"Unique Unmatched Audio" (provider="external-portal").',
        ),
      );
      expect(searchQueries, contains('Unique Unmatched Audio'));
      expect(grabbedRelease, isNull);

      // (c) Search-and-match fallback preserves original request.externalId.
      searchQueries.clear();
      runnerSearchItems = <Map<String, Object?>>[
        <String, Object?>{
          'providerId': 'ext-dlsite',
          'externalId': 'dl-audio-777',
          'title': 'Fallback Title Audio',
          'contentRating': 'safe',
        },
      ];
      enqueueFulfill('req_search_match', <String, Object?>{
        'providerId': 'external-portal',
        'externalId': 'EXT-777',
        'title': 'Fallback Title Audio',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      final matchedReq = db.requests.findById('req_search_match')!;
      expect(matchedReq.status, 'completed');
      expect(matchedReq.libraryExternalId, 'EXT-777');
      expect(planExternalIds.last, 'dl-audio-777');

      // (d) Cancellation during search probe stops immediately without Prowlarr.
      cancelOnSearch = true;
      activeCancelId = 'req_cancel_probe';
      prowlarrCategories = null;
      enqueueFulfill('req_cancel_probe', <String, Object?>{
        'providerId': 'external-portal',
        'externalId': 'EXT-888',
        'title': 'Cancel Me Audio',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_cancel_probe')!.status, 'cancelled');
      expect(prowlarrCategories, isNull);

      // (e) Prowlarr fallback grabs matching release on audioIndexerCategories.
      cancelOnSearch = false;
      runnerSearchItems = const <Map<String, Object?>>[];
      prowlarrResults = <Map<String, Object?>>[
        <String, Object?>{
          'guid': 'g-audio-ok',
          'indexerId': 9,
          'title': '[Circle] Rainy Night [RJ03000030]',
          'size': 4096,
          'protocol': 'usenet',
        },
      ];
      enqueueFulfill('req_prowlarr_fb', <String, Object?>{
        'providerId': 'external-portal',
        'externalId': 'RJ03000030',
        'title': 'Rainy Night',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      expect(prowlarrCategories, <String>['3000', '3030', '3040']);
      expect(grabbedRelease, <String, Object?>{
        'guid': 'g-audio-ok',
        'indexerId': 9,
      });
      expect(db.requests.findById('req_prowlarr_fb')!.status, 'downloading');
    });

    test('submits KeigoSub strictly opt-in, warns when unconfigured, and stays non-fatal on DomainError', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final submittedBodies = <Map<String, Object?>>[];
      var failKeigoSub = false;
      final configuredKeigoSub = KeigoSubClient(
        baseUrl: 'http://keigosub.local:8080',
        apiKey: 'ks-key',
        httpClient: MockClient((http.Request request) async {
          if (failKeigoSub) {
            return http.Response('boom', 502);
          }
          submittedBodies.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('{"job_id":"ks-1","status":"queued"}', 202);
        }),
      );
      addTearDown(configuredKeigoSub.close);

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'ks_optin',
        database: db,
      );
      final sourceDir = Directory(path.join(harness.dataDirectory.path, 'src'));
      await sourceDir.create(recursive: true);
      await File(path.join(sourceDir.path, '01.flac'))
          .writeAsBytes(<int>[1, 2]);

      final configuredPromotion = LibraryPromotionService(
        database: db,
        asmrImporter: harness.asmrImporter,
        jellyfinNotifier: harness.jellyfinNotifier,
        keigoSubClient: configuredKeigoSub,
      );
      final configuredWorker = JobWorker(
        database: db,
        dataDirectory: harness.dataDirectory,
        extensionService: harness.extensionService,
        runnerClient: harness.runnerClient,
        libraryPromotionService: configuredPromotion,
        webhookDispatcher: harness.webhookDispatcher,
        redactor: harness.redactor,
      );

      void enqueueImport(String reqId, {required bool translate}) {
        harness.insertRequest(
          remoteRequestId: reqId,
          externalId: reqId,
          title: 'Work $reqId',
        );
        db.jobs.enqueue(
          jobType: 'import_directory',
          maxAttempts: 1,
          payload: <String, Object?>{
            'remoteRequestId': reqId,
            'sourcePath': 'src',
            'request': <String, Object?>{
              'externalId': reqId,
              'title': 'Work $reqId',
              'translate': translate,
              'requestedBy': 'tester',
            },
          },
        );
      }

      // 1. translate: false skips KeigoSub completely.
      enqueueImport('req_ks_off', translate: false);
      expect(await configuredWorker.processNextAvailable(), isTrue);
      expect(submittedBodies, isEmpty);

      // 2. translate: true submits source: 'phonarr'.
      enqueueImport('req_ks_on', translate: true);
      expect(await configuredWorker.processNextAvailable(), isTrue);
      expect(submittedBodies, hasLength(1));
      expect(submittedBodies.single['source'], 'phonarr');

      // 3. DomainError from KeigoSub is non-fatal.
      failKeigoSub = true;
      enqueueImport('req_ks_err', translate: true);
      expect(await configuredWorker.processNextAvailable(), isTrue);
      final errReq = db.requests.findById('req_ks_err')!;
      expect(errReq.status, 'completed');
      expect(errReq.message, contains('KeigoSub submission skipped'));

      // 4. translate: true when unconfigured adds warning without failing import.
      final unconfiguredWorker = harness.buildWorker();
      enqueueImport('req_ks_unconf', translate: true);
      expect(await unconfiguredWorker.processNextAvailable(), isTrue);
      final unconfReq = db.requests.findById('req_ks_unconf')!;
      expect(unconfReq.status, 'completed');
      expect(
        unconfReq.message,
        contains('Translation requested, but KeigoSub is not configured.'),
      );
    });

    test('handles translateOnly for library hits, unconfigured/failing KeigoSub, active-job attach, and missing works', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);

      const secretApiKey = 'phonarr-ks-secret-xyz';
      final submittedBodies = <Map<String, Object?>>[];
      var failKeigoSub = false;
      final webhookEvents = <Map<String, Object?>>[];
      final configuredKeigoSub = KeigoSubClient(
        baseUrl: 'http://keigosub.local:8080',
        apiKey: secretApiKey,
        httpClient: MockClient((http.Request request) async {
          if (failKeigoSub) {
            return http.Response('boom $secretApiKey', 502);
          }
          submittedBodies.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('{"job_id":"ks-tr-1","status":"queued"}', 202);
        }),
      );
      addTearDown(configuredKeigoSub.close);

      final redactor = SecretRedactor()..register(secretApiKey);
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'tr_only',
        database: db,
        redactor: redactor,
        webhookUrl: 'http://webhook.local/hook',
        webhookSecret: 'hook-secret',
        webhookHttpClient: MockClient((request) async {
          webhookEvents.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('ok', 200);
        }),
      );
      final sourceDir = Directory(path.join(harness.dataDirectory.path, 'src'));
      await sourceDir.create(recursive: true);
      await File(path.join(sourceDir.path, '01.flac'))
          .writeAsBytes(<int>[1, 2]);

      final workDir = Directory(
        path.join(harness.asmrDirectory.path, 'work-1'),
      );
      final scriptsDir = Directory(path.join(workDir.path, '_scripts'));
      await scriptsDir.create(recursive: true);
      final scriptFile = File(path.join(scriptsDir.path, 'track01.txt'));
      await scriptFile.writeAsString('script line');

      db.works.upsert(
        AsmrWorkRecord(
          externalId: 'RJ22223333',
          providerId: 'retail',
          workCode: 'RJ22223333',
          title: 'Existing ASMR',
          circle: 'Circle One',
          voiceActors: const <String>['CV A'],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'work-1',
          trackCount: 1,
          hasScripts: true,
          hasExtras: false,
          extrasCount: 0,
          updatedAt: formatSqliteUtcTimestamp(DateTime.utc(2026, 12, 1)),
        ),
      );

      final configuredPromotion = LibraryPromotionService(
        database: db,
        asmrImporter: harness.asmrImporter,
        jellyfinNotifier: harness.jellyfinNotifier,
        keigoSubClient: configuredKeigoSub,
      );
      final configuredWorker = JobWorker(
        database: db,
        dataDirectory: harness.dataDirectory,
        extensionService: harness.extensionService,
        runnerClient: harness.runnerClient,
        libraryPromotionService: configuredPromotion,
        webhookDispatcher: harness.webhookDispatcher,
        redactor: redactor,
      );

      void enqueueTranslateOnly(
        String reqId, {
        required String providerId,
        required String externalId,
        required String title,
        Map<String, Object?> extraOptions = const <String, Object?>{},
        DateTime? timestamp,
      }) {
        harness.insertRequest(
          remoteRequestId: reqId,
          providerId: providerId,
          externalId: externalId,
          title: title,
          timestamp: timestamp,
        );
        db.jobs.enqueue(
          jobType: 'fulfill_request',
          maxAttempts: 3,
          payload: <String, Object?>{
            'remoteRequestId': reqId,
            'request': <String, Object?>{
              'providerId': providerId,
              'externalId': externalId,
              'title': title,
              'translate': true,
              'requestedBy': 'tester',
              'options': <String, Object?>{
                'translateOnly': true,
                ...extraOptions,
              },
            },
          },
        );
      }

      // 1. Library hit submits directly to KeigoSub without downloading.
      enqueueTranslateOnly(
        'req_tr_lib',
        providerId: 'retail',
        externalId: 'RJ22223333',
        title: 'Existing ASMR',
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      final libReq = db.requests.findById('req_tr_lib')!;
      expect(libReq.status, 'completed');
      expect(libReq.progressPercent, 100);
      expect(libReq.stage, 'translated');
      expect(libReq.libraryExternalId, 'RJ22223333');
      expect(submittedBodies, hasLength(1));
      expect(submittedBodies.last['source'], 'phonarr');
      expect(submittedBodies.last['target_path'], workDir.path);
      expect(submittedBodies.last['script_paths'], <String>[scriptFile.path]);
      expect(
        db.works.findByKey('retail', 'RJ22223333')!.subtitlesStatus,
        'queued',
      );
      expect(webhookEvents.last['stage'], 'translated');

      // 2. KeigoSub HTTP failure fails loudly with redacted error and records DB error state.
      failKeigoSub = true;
      enqueueTranslateOnly(
        'req_tr_ks_fail',
        providerId: 'retail',
        externalId: 'RJ22223333',
        title: 'Existing ASMR',
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      final failReq = db.requests.findById('req_tr_ks_fail')!;
      expect(failReq.status, 'failed');
      expect(failReq.error, isNotNull);
      expect(failReq.error, isNot(contains(secretApiKey)));
      expect(
        db.works.findByKey('retail', 'RJ22223333')!.subtitlesStatus,
        'error',
      );
      failKeigoSub = false;

      // 3. Unconfigured KeigoSub fails loudly.
      final unconfiguredWorker = harness.buildWorker();
      enqueueTranslateOnly(
        'req_tr_unconf',
        providerId: 'retail',
        externalId: 'RJ22223333',
        title: 'Existing ASMR',
      );
      expect(await unconfiguredWorker.processNextAvailable(), isTrue);
      final unconfReq = db.requests.findById('req_tr_unconf')!;
      expect(unconfReq.status, 'failed');
      expect(
        unconfReq.error,
        contains('Translation requested, but KeigoSub is not configured.'),
      );

      // 4. Active-job attach via findActiveByMedia sets translate_requested=1
      //    and triggers KeigoSub on promotion.
      harness.insertRequest(
        remoteRequestId: 'req_dl_active',
        providerId: 'retail',
        externalId: 'RJ99998888',
        title: 'Active Work',
        status: 'downloading',
        progressPercent: 50,
      );
      enqueueTranslateOnly(
        'req_tr_attach',
        providerId: 'retail',
        externalId: 'RJ99998888',
        title: 'Active Work',
        timestamp: DateTime.utc(2026, 12, 1, 0, 0, 5),
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      final attachReq = db.requests.findById('req_tr_attach')!;
      expect(attachReq.status, 'completed');
      expect(attachReq.stage, 'attached');
      expect(attachReq.message, contains('req_dl_active'));
      expect(db.requests.isTranslateRequested('req_dl_active'), isTrue);

      db.jobs.enqueue(
        jobType: 'import_directory',
        maxAttempts: 1,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_dl_active',
          'sourcePath': 'src',
          'request': <String, Object?>{
            'providerId': 'retail',
            'externalId': 'RJ99998888',
            'title': 'Active Work',
            'translate': false,
            'requestedBy': 'tester',
          },
        },
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_dl_active')!.status, 'completed');
      expect(submittedBodies, hasLength(2));
      expect(submittedBodies.last['external_id'], 'RJ99998888');

      // 5. Missing work fails loudly.
      enqueueTranslateOnly(
        'req_tr_missing',
        providerId: 'retail',
        externalId: 'RJ00000000',
        title: 'Missing Work',
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      final missingReq = db.requests.findById('req_tr_missing')!;
      expect(missingReq.status, 'failed');
      expect(
        missingReq.error,
        contains('not in the library or active queue yet'),
      );
    });

    test(
      'fails releaseOverride terminally when Prowlarr is not configured',
      () async {
        final harness = JobWorkerHarness.create(
          tempDir: tempDir,
          name: 'override_no_prowlarr',
        );
        final worker = harness.buildWorker();
        harness.insertRequest(
          remoteRequestId: 'req_override_no_p',
          externalId: 'RJ099999',
          title: 'Override Without Prowlarr',
        );
        final job = harness.database.jobs.enqueue(
          jobType: 'fulfill_request',
          maxAttempts: 3,
          payload: const <String, Object?>{
            'remoteRequestId': 'req_override_no_p',
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': 'RJ099999',
              'title': 'Override Without Prowlarr',
              'requestedBy': 'tester',
              'releaseOverride': <String, Object?>{
                'guid': 'g-1',
                'indexerId': 1,
              },
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        final updatedJob = harness.database.jobs.listRecent().firstWhere(
          (row) => row.id == job.id,
        );
        expect(updatedJob.status, 'failed');
        expect(updatedJob.attempts, 1);
        expect(
          harness.database.requests.findById('req_override_no_p')!.error,
          'Release override requires Prowlarr to be configured.',
        );
      },
    );

    test('enforces strict wildcard host boundaries, avoids raw externalId collision, extracts workCode from sourceUrl/title, and retries transient step 3 errors', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final extDir = Directory(path.join(tempDir.path, 'batch_a_phonarr_ext'));
      await extDir.create(recursive: true);
      final extFile = File(path.join(extDir.path, 'sub.px'));
      const pxBytes = <int>[9, 8, 7];
      await extFile.writeAsBytes(pxBytes);
      final sha = sha256.convert(pxBytes).toString();

      db.extensions.upsertDiscoveredExtension(
        id: 'ext-sub',
        repoId: 'repo-1',
        name: 'Subdomain Audio',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/sub.px',
        sha256: sha,
        allowedHosts: const <String>['*.sub.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['download'],
      );
      db.extensions.setArtifactPath('ext-sub', extFile.path);
      db.extensions.approveExtension('ext-sub', sha);

      var failSearch = false;
      var planCalls = 0;
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'batch_a_phonarr',
        database: db,
        runnerHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-sub',
                'sha256': sha,
                'sizeBytes': pxBytes.length,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/search') {
            if (failSearch) {
              return http.Response('upstream error', 502);
            }
            return http.Response(
              jsonEncode(const <String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'providerId': 'ext-sub',
                    'externalId': '42',
                    'title': 'Unrelated Audio Drama',
                    'contentRating': 'safe',
                  },
                ],
                'hasMore': false,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/download_plan') {
            planCalls += 1;
            return http.Response('unexpected plan call', 404);
          }
          return http.Response('unexpected', 404);
        }),
      );
      final worker = harness.buildWorker();

      // 1a. *.sub.example.com must NOT match apex sub.example.com or example.com.
      harness.insertRequest(
        remoteRequestId: 'req_wildcard_apex',
        externalId: 'UNIQUE-APEX',
        title: 'Apex Domain Audio',
        providerId: 'other-portal',
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 1,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_wildcard_apex',
          'request': <String, Object?>{
            'providerId': 'other-portal',
            'externalId': 'UNIQUE-APEX',
            'sourceUrl': 'https://sub.example.com/work/apex',
            'title': 'Apex Domain Audio',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(planCalls, 0);
      expect(db.requests.findById('req_wildcard_apex')!.status, 'failed');

      // 1b. Step 3 raw numeric externalId "42" must NOT collide across providers.
      harness.insertRequest(
        remoteRequestId: 'req_raw_id_collision',
        externalId: '42',
        title: 'Completely Different Audio',
        providerId: 'other-portal',
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 1,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_raw_id_collision',
          'request': <String, Object?>{
            'providerId': 'other-portal',
            'externalId': '42',
            'sourceUrl': 'https://unrelated.example.org/work/42',
            'title': 'Completely Different Audio',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(planCalls, 0);
      expect(db.requests.findById('req_raw_id_collision')!.status, 'failed');

      // 2. Transient search error reschedules job instead of failing terminally.
      failSearch = true;
      harness.insertRequest(
        remoteRequestId: 'req_transient_p',
        externalId: 'EXT-P1',
        title: 'Transient Audio',
        providerId: 'other-portal',
      );
      final retryJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 3,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_transient_p',
          'request': <String, Object?>{
            'providerId': 'other-portal',
            'externalId': 'EXT-P1',
            'title': 'Transient Audio',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final retried = db.jobs.listRecent().firstWhere(
        (row) => row.id == retryJob.id,
      );
      expect(retried.status, 'pending');
      expect(retried.attempts, 1);
      expect(db.requests.findById('req_transient_p')!.status, 'queued');

      // 3. _importAndComplete extracts workCode from sourceUrl/title when externalId lacks it.
      final srcDir = Directory(path.join(harness.dataDirectory.path, 'wc_src'));
      await srcDir.create(recursive: true);
      await File(path.join(srcDir.path, '01.flac')).writeAsBytes(<int>[1, 2]);
      harness.insertRequest(
        remoteRequestId: 'req_wc_url',
        externalId: 'PORTAL-99',
        title: 'Rainy Afternoon',
        providerId: 'other-portal',
      );
      db.jobs.enqueue(
        jobType: 'import_directory',
        maxAttempts: 1,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_wc_url',
          'sourcePath': 'wc_src',
          'request': <String, Object?>{
            'providerId': 'other-portal',
            'externalId': 'PORTAL-99',
            'sourceUrl': 'https://www.dlsite.com/maniax/work/=/product_id/RJ01234567.html',
            'title': 'Rainy Afternoon',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.works.findByKey('other-portal', 'PORTAL-99')!.workCode,
        'RJ01234567',
      );
    });

    test('PhonarrApp.create with fixed past clock lets createRequest run immediately via processNextAvailable', () async {
      final pastClock = DateTime.utc(2020, 1, 2, 3, 4, 5);
      final dataDir = Directory(path.join(tempDir.path, 'past_app_data'));
      final configDir = Directory(path.join(tempDir.path, 'past_app_config'));
      final asmrDir = Directory(path.join(tempDir.path, 'past_app_asmr'));
      final doujinDir = Directory(path.join(tempDir.path, 'past_app_doujin'));
      final db = PhonarrDatabase.inMemory();
      final app = PhonarrApp.create(
        config: PhonarrConfig(
          bindHost: '127.0.0.1',
          port: 8090,
          authMode: AuthMode.local,
          configDir: configDir.path,
          dataDir: dataDir.path,
          asmrDir: asmrDir.path,
          doujinshiDir: doujinDir.path,
          webhookInstanceId: 'phonarr',
        ),
        database: db,
        clock: () => pastClock,
      );
      addTearDown(app.close);

      final created = await app.fulfillmentService.createRequest(
        const FulfillmentRequestPayload(
          providerId: 'local',
          externalId: 'PAST-P1',
          title: 'Past Clock Audio',
          requestedBy: 'tester',
        ),
      );
      expect(await app.jobWorker.processNextAvailable(now: pastClock), isTrue);
      expect(db.requests.findById(created.remoteRequestId)!.status, 'failed');
    });

    test('serializes isAdult on getRequestsStatus and ratchets false -> true without downgrading', () async {
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'adult_status_phonarr',
      );
      final db = harness.database;
      final fulfillmentService = FulfillmentService(
        database: db,
        asmrDirectory: harness.asmrDirectory,
        extensionService: harness.extensionService,
        runnerClient: harness.runnerClient,
        coverCacheService: CoverCacheService(
          coversDirectory: Directory(path.join(tempDir.path, 'as_covers')),
          fetchRunnerMedia: (_) async => throw UnimplementedError(),
        ),
        prowlarrClient: null,
        libraryPromotionService: harness.libraryPromotionService,
        extrasService: ExtrasService(
          asmrDirectory: harness.asmrDirectory,
          doujinshiDirectory: Directory(path.join(tempDir.path, 'as_doujin')),
          database: db,
        ),
        jellyfinNotifier: harness.jellyfinNotifier,
        keigoSubClient: harness.keigoSubClient,
        webhookDispatcher: harness.webhookDispatcher,
      );

      final created = await fulfillmentService.createRequest(
        const FulfillmentRequestPayload(
          providerId: 'local',
          externalId: 'ADULT-P1',
          title: 'Adult Status Test',
          isAdult: false,
          requestedBy: 'tester',
        ),
      );
      expect(created.isAdult, isFalse);
      expect(
        fulfillmentService
            .getRequestsStatus(<String>[created.remoteRequestId])
            .single
            .toJson()['isAdult'],
        isFalse,
      );

      db.requests.updateProgress(
        remoteRequestId: created.remoteRequestId,
        status: 'importing',
        progressPercent: 80,
        stage: 'importing',
        isAdult: true,
      );
      expect(
        fulfillmentService
            .getRequestsStatus(<String>[created.remoteRequestId])
            .single
            .isAdult,
        isTrue,
      );

      db.requests.updateProgress(
        remoteRequestId: created.remoteRequestId,
        status: 'completed',
        progressPercent: 100,
        stage: 'completed',
        isAdult: false,
      );
      expect(
        fulfillmentService
            .getRequestsStatus(<String>[created.remoteRequestId])
            .single
            .isAdult,
        isTrue,
      );
    });

    test('awaits startup recovery webhooks in stop() and natural-sorts archives in CompletedDownloadImporter', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final webhookStarted = Completer<void>();
      final webhookRelease = Completer<void>();
      var webhookFinished = false;
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'slice2_phonarr',
        database: db,
        webhookUrl: 'http://uniseerr.local:3000/api/v1/webhooks/fulfillment',
        webhookSecret: 'hook-secret',
        webhookHttpClient: MockClient((_) async {
          if (!webhookStarted.isCompleted) {
            webhookStarted.complete();
          }
          await webhookRelease.future;
          webhookFinished = true;
          return http.Response('{}', 200);
        }),
      );
      final worker = harness.buildWorker();
      harness.insertRequest(
        remoteRequestId: 'req_ph_recover',
        providerId: 'local',
        externalId: 'PH-REC-1',
        title: 'Recover Phonarr',
        status: 'downloading',
      );
      final recoverJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 1,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_ph_recover',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'PH-REC-1',
            'title': 'Recover Phonarr',
            'requestedBy': 'tester',
          },
        },
      );
      expect(db.jobs.claimNextDue()?.id, recoverJob.id);

      worker.start();
      await webhookStarted.future;
      final stopFuture = worker.stop();
      expect(webhookFinished, isFalse);
      webhookRelease.complete();
      await stopFuture;
      expect(webhookFinished, isTrue);

      // Verify natural archive sorting: part2.zip precedes part10.zip.
      final downloadDir = Directory(path.join(tempDir.path, 'natural_dl'))
        ..createSync(recursive: true);
      await File(path.join(downloadDir.path, 'part10.zip'))
          .writeAsBytes(<int>[1]);
      await File(path.join(downloadDir.path, 'part2.zip'))
          .writeAsBytes(<int>[2]);
      final extractedOrder = <String>[];
      final importer = CompletedDownloadImporter(
        dataDirectory: harness.dataDirectory,
        archiveExtractor: _RecordingArchiveExtractor(
          onExtract: (archiveFile) async {
            extractedOrder.add(path.basename(archiveFile.path));
          },
        ),
        archiveQuotas: const ArchiveQuotas(),
        maxArchiveCount: 10,
      );
      await importer.withPreparedDirectory(
        remoteRequestId: 'req_natural',
        localPath: downloadDir.path,
        assertActive: () {},
        onReady: (_) async {},
      );
      expect(extractedOrder, <String>['part2.zip', 'part10.zip']);
    });
  });
}

final class _RecordingArchiveExtractor extends ArchiveExtractor {
  const _RecordingArchiveExtractor({required this.onExtract});

  final Future<void> Function(File archiveFile) onExtract;

  @override
  Future<void> extract(
    File archiveFile,
    Directory targetDirectory, {
    ArchiveQuotas quotas = const ArchiveQuotas(),
  }) => onExtract(archiveFile);
}
