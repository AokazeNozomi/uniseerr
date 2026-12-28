import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:phonarr/src/services/runner_download_executor.dart';
import 'package:test/test.dart';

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
  });
}
