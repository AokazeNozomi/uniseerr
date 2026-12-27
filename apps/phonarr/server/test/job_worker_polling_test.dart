import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'job_worker_fixture.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('phonarr_polling_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('JobWorker polling, matching, terminal failures, and throttling', () {
    test('aligns byte limits and enforces cancellation, poll cap, matching, and redaction', () async {
      expect(JobWorker.defaultMaxDownloadBytes, 256 * 1024 * 1024);
      expect(
        RunnerRpcClient.defaultMaxResponseBytes,
        greaterThanOrEqualTo(((256 * 1024 * 1024 + 2) ~/ 3) * 4 + 65536),
      );

      final redactor = SecretRedactor(<String>['super-secret-token-999']);
      final logs = <String>[];
      final logger = Logger('test.worker')
        ..onRecord.listen((record) => logs.add(record.message));
      final webhooks = <String>[];
      var sabPollCalls = 0;

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sab.local:8080',
        apiKey: 'sab-secret',
        httpClient: MockClient((_) async {
          sabPollCalls += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'wrong-id',
                    'name': '[RJ123456] Exact Name Match',
                    'category': 'asmr',
                    'status': 'Failed',
                    'fail_message': 'leak super-secret-token-999',
                  },
                ],
              },
            }),
            200,
          );
        }),
      );
      addTearDown(sabClient.close);

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'poll',
        redactor: redactor,
        webhookUrl: 'http://webhook.local/hook',
        webhookSecret: 'webhook-hmac-secret',
        webhookHttpClient: MockClient((http.Request request) async {
          webhooks.add(request.body);
          return http.Response('ok', 200);
        }),
        logger: logger,
      );
      final worker = harness.buildWorker(
        sabnzbdClient: sabClient,
        maxPollAttempts: 2,
        logger: logger,
      );

      harness.insertRequest(
        remoteRequestId: 'req_cancelled',
        externalId: 'RJ123456',
        title: 'Cancelled',
        status: 'cancelled',
        progressPercent: 10,
      );
      harness.database.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancelled',
          'request': <String, Object?>{
            'externalId': 'RJ123456',
            'title': 'Cancelled',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(sabPollCalls, 0);

      harness.insertRequest(
        remoteRequestId: 'req_poll_cap',
        externalId: 'RJ123456',
        title: 'Poll Cap',
        status: 'downloading',
        progressPercent: 10,
      );
      harness.database.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_poll_cap',
          'request': <String, Object?>{
            'externalId': 'RJ123456',
            'title': 'Poll Cap',
            'requestedBy': 'tester',
          },
          'downloadId': 'expected-nzo-id',
          'pollCount': 0,
        },
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isFalse);
      expect(sabPollCalls, 2);
      expect(
        harness.database.requests.findById('req_poll_cap')!.status,
        'failed',
      );

      // SABnzbd failed terminates immediately even with maxAttempts: 60.
      harness.insertRequest(
        remoteRequestId: 'req_sab_terminal',
        externalId: 'RJ123456',
        title: 'Redact',
        status: 'downloading',
        progressPercent: 10,
      );
      final sabJob = harness.database.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_sab_terminal',
          'request': <String, Object?>{
            'externalId': 'RJ123456',
            'title': 'Redact',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        maxAttempts: 60,
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await worker.processNextAvailable(), isTrue);
      final failedRequest = harness.database.requests.findById(
        'req_sab_terminal',
      )!;
      expect(failedRequest.status, 'failed');
      expect(failedRequest.error, contains('SABnzbd download failed'));
      expect(failedRequest.error, isNot(contains('super-secret-token-999')));
      expect(failedRequest.error, contains('[REDACTED]'));
      expect(logs.join('\n'), isNot(contains('super-secret-token-999')));
      expect(webhooks.join('\n'), isNot(contains('super-secret-token-999')));
      final savedSabJob = harness.database.jobs.listRecent().firstWhere(
        (j) => j.id == sabJob.id,
      );
      expect(savedSabJob.status, 'failed');
      expect(savedSabJob.attempts, 1);

      // Short externalId (< 6 chars) must never match by substring.
      harness.insertRequest(
        remoteRequestId: 'req_short_id',
        externalId: 'RJ123',
        title: 'Short Id',
        status: 'downloading',
        progressPercent: 10,
      );
      harness.database.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_short_id',
          'request': <String, Object?>{
            'externalId': 'RJ123',
            'title': 'Short Id',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        maxAttempts: 1,
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        harness.database.requests.findById('req_short_id')!.status,
        'downloading',
      );
      harness.database.jobs.cancelForRequest('req_short_id');

      // Word-boundary check: RJ123456 does not match [RJ1234567].
      final boundarySab = SabnzbdClient(
        baseUrl: 'http://sab.local:8080',
        apiKey: 'sab-secret',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'longer-id',
                    'name': '[RJ1234567] Longer ID',
                    'category': 'asmr',
                    'status': 'Failed',
                    'fail_message': 'wrong item',
                  },
                ],
              },
            }),
            200,
          );
        }),
      );
      addTearDown(boundarySab.close);
      final boundaryWorker = harness.buildWorker(
        sabnzbdClient: boundarySab,
        maxPollAttempts: 2,
        logger: logger,
      );
      harness.insertRequest(
        remoteRequestId: 'req_boundary',
        externalId: 'RJ123456',
        title: 'Boundary',
        status: 'downloading',
        progressPercent: 10,
      );
      harness.database.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_boundary',
          'request': <String, Object?>{
            'externalId': 'RJ123456',
            'title': 'Boundary',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        maxAttempts: 1,
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await boundaryWorker.processNextAvailable(), isTrue);
      expect(
        harness.database.requests.findById('req_boundary')!.status,
        'downloading',
      );
    });

    test('terminates qBittorrent error/missingFiles states with maxAttempts 60 and throttles unchanged progress webhooks', () async {
      final torrentResponse = <Map<String, Object?>>[
        <String, Object?>{
          'hash': 'hash-err',
          'name': '[RJ710001] Broken Torrent',
          'state': 'error',
          'category': 'asmr',
          'progress': 0.25,
          'content_path': 'qb/broken',
          'save_path': 'qb',
        },
        <String, Object?>{
          'hash': 'hash-missing-files',
          'name': '[RJ710002] Missing Files',
          'state': 'missingFiles',
          'category': 'asmr',
          'progress': 0.5,
          'content_path': 'qb/missing',
          'save_path': 'qb',
        },
        <String, Object?>{
          'hash': 'hash-prog',
          'name': '[RJ710003] Progress',
          'state': 'downloading',
          'category': 'asmr',
          'progress': 0.5,
          'content_path': 'qb/prog',
          'save_path': 'qb',
        },
      ];
      final webhooks = <Map<String, Object?>>[];
      final qbClient = QbittorrentClient(
        baseUrl: 'http://qb.local:8080',
        username: 'admin',
        password: 'password',
        httpClient: MockClient((http.Request request) async {
          if (request.url.path == '/api/v2/auth/login') {
            return http.Response(
              'Ok.',
              200,
              headers: const <String, String>{
                'set-cookie': 'SID=fake-sid; Path=/',
              },
            );
          }
          return http.Response(jsonEncode(torrentResponse), 200);
        }),
      );
      addTearDown(qbClient.close);

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'qb_term',
        webhookUrl: 'http://webhook.local/hook',
        webhookSecret: 'secret',
        webhookHttpClient: MockClient((http.Request request) async {
          webhooks.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('ok', 200);
        }),
      );
      final worker = harness.buildWorker(
        qbittorrentClient: qbClient,
        maxPollAttempts: 10,
      );

      for (final entry in const <(String, String, String)>[
        ('req_qb_err', 'RJ710001', 'hash-err'),
        ('req_qb_missing', 'RJ710002', 'hash-missing-files'),
      ]) {
        harness.insertRequest(
          remoteRequestId: entry.$1,
          externalId: entry.$2,
          status: 'downloading',
          progressPercent: 10,
          downloadId: entry.$3,
        );
        harness.database.jobs.enqueue(
          jobType: 'poll_download',
          payload: <String, Object?>{
            'remoteRequestId': entry.$1,
            'downloadId': entry.$3,
            'request': <String, Object?>{
              'externalId': entry.$2,
              'title': entry.$1,
              'requestedBy': 'tester',
            },
            'pollCount': 0,
          },
          maxAttempts: 60,
          nextRunAt: DateTime.now().toUtc().subtract(
            const Duration(seconds: 1),
          ),
        );
      }

      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      for (final id in const <String>['req_qb_err', 'req_qb_missing']) {
        expect(harness.database.requests.findById(id)!.status, 'failed');
        final job = harness.database.jobs.listRecent().firstWhere(
          (j) => j.payload['remoteRequestId'] == id,
        );
        expect(job.status, 'failed');
        expect(job.attempts, 1);
      }

      webhooks.clear();
      harness.insertRequest(
        remoteRequestId: 'req_inplace_poll',
        externalId: 'RJ710003',
        title: 'In-place Poll',
        status: 'downloading',
        progressPercent: 10,
        downloadId: 'hash-prog',
      );
      final originalJob = harness.database.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_inplace_poll',
          'downloadId': 'hash-prog',
          'request': <String, Object?>{
            'externalId': 'RJ710003',
            'title': 'In-place Poll',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );

      // Three polls at identical 50% progress emit only one progress webhook.
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(webhooks, hasLength(1));
      expect(webhooks.single['progressPercent'], 40.0);

      final pollJobs = harness.database.jobs
          .listRecent()
          .where((j) => j.payload['remoteRequestId'] == 'req_inplace_poll')
          .toList();
      expect(pollJobs, hasLength(1));
      expect(pollJobs.single.id, originalJob.id);
      expect(pollJobs.single.status, 'pending');
      expect(pollJobs.single.attempts, 0);
      expect(pollJobs.single.payload['pollCount'], 3);
      expect(pollJobs.single.lastError, isNull);
    });

    test('matches Prowlarr grabs in SABnzbd and qBittorrent without putting guid in downloadId', () async {
      final harness = JobWorkerHarness.create(tempDir: tempDir, name: 'grab');
      final sabCompletedDir = Directory(
        path.join(harness.dataDirectory.path, 'sab', 'work_bj'),
      );
      final qbCompletedDir = Directory(
        path.join(harness.dataDirectory.path, 'qb', 'exact_title'),
      );
      await sabCompletedDir.create(recursive: true);
      await qbCompletedDir.create(recursive: true);
      await File(path.join(sabCompletedDir.path, '01.mp3'))
          .writeAsBytes(<int>[1, 2, 3]);
      await File(path.join(qbCompletedDir.path, '01.mp3'))
          .writeAsBytes(<int>[4, 5, 6]);

      final grabbedGuids = <String>[];
      final prowlarrClient = ProwlarrClient(
        baseUrl: 'http://prowlarr.local:9696',
        apiKey: 'prowlarr-key',
        httpClient: MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          grabbedGuids.add(body['guid'] as String);
          return http.Response('{}', 200);
        }),
      );
      addTearDown(prowlarrClient.close);

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sab.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'real-sab-nzo-999',
                    'name': 'Circle [BJ01234567] Audio Archive',
                    'category': 'asmr',
                    'status': 'Completed',
                    'storage': 'sab/work_bj',
                  },
                ],
              },
            }),
            200,
          );
        }),
      );
      addTearDown(sabClient.close);

      final qbClient = QbittorrentClient(
        baseUrl: 'http://qb.local:8080',
        username: 'admin',
        password: 'password',
        httpClient: MockClient((http.Request request) async {
          if (request.url.path == '/api/v2/auth/login') {
            return http.Response(
              'Ok.',
              200,
              headers: const <String, String>{
                'set-cookie': 'SID=fake-sid; Path=/',
              },
            );
          }
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'hash': 'real-qb-hash-111',
                'name': 'exact title release',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': 'qb/exact_title',
                'save_path': 'qb',
              },
            ]),
            200,
          );
        }),
      );
      addTearDown(qbClient.close);

      final worker = harness.buildWorker(
        prowlarrClient: prowlarrClient,
        sabnzbdClient: sabClient,
        qbittorrentClient: qbClient,
      );

      harness.insertRequest(
        remoteRequestId: 'req_grab_sab',
        externalId: 'short',
        title: '  [BJ01234567] Sample Voicework  ',
      );
      harness.database.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_grab_sab',
          'request': <String, Object?>{
            'externalId': 'short',
            'title': '  [BJ01234567] Sample Voicework  ',
            'requestedBy': 'tester',
            'releaseOverride': <String, Object?>{
              'guid': 'prowlarr-indexer-guid-abc',
              'indexerId': 4,
              'title': 'override',
              'sizeBytes': 1024,
              'protocol': 'usenet',
            },
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(grabbedGuids, <String>['prowlarr-indexer-guid-abc']);
      expect(
        harness.database.requests.findById('req_grab_sab')!.downloadId,
        isNull,
      );
      final sabPollJob = harness.database.jobs.listRecent().firstWhere(
        (job) => job.jobType == 'poll_download',
      );
      expect(sabPollJob.payload.containsKey('downloadId'), isFalse);
      expect(sabPollJob.payload['prowlarrGuid'], 'prowlarr-indexer-guid-abc');
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        harness.database.requests.findById('req_grab_sab')!.status,
        'completed',
      );

      harness.insertRequest(
        remoteRequestId: 'req_grab_qb',
        externalId: 'id2',
        title: '  EXACT TITLE RELEASE ',
      );
      harness.database.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_grab_qb',
          'request': <String, Object?>{
            'externalId': 'id2',
            'title': '  EXACT TITLE RELEASE ',
            'requestedBy': 'tester',
            'releaseOverride': <String, Object?>{
              'guid': 'prowlarr-indexer-guid-def',
              'indexerId': 5,
              'title': 'override',
              'sizeBytes': 1024,
              'protocol': 'torrent',
            },
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        harness.database.requests.findById('req_grab_qb')!.status,
        'completed',
      );
    });

    test(
      'stays cancelled when request is cancelled during a failing poll',
      () async {
        final db = PhonarrDatabase.inMemory();
        addTearDown(db.close);
        final webhookStatuses = <String>[];
        final sabClient = SabnzbdClient(
          baseUrl: 'http://sab.local:8080',
          apiKey: 'sab-key',
          httpClient: MockClient((_) async {
            db.requests.updateProgress(
              remoteRequestId: 'req_cancel_fail',
              status: 'cancelled',
              progressPercent: 10,
              stage: 'cancelled',
            );
            return http.Response(
              jsonEncode(<String, Object?>{
                'history': <String, Object?>{
                  'slots': <Map<String, Object?>>[
                    <String, Object?>{
                      'nzo_id': 'nzo-cancel',
                      'name': '[RJ777777] Cancel Test',
                      'category': 'asmr',
                      'status': 'Failed',
                      'fail_message': 'boom',
                    },
                  ],
                },
              }),
              200,
            );
          }),
        );
        addTearDown(sabClient.close);

        final harness = JobWorkerHarness.create(
          tempDir: tempDir,
          name: 'cancel_poll',
          database: db,
          webhookUrl: 'http://webhook.local/hook',
          webhookSecret: 'secret',
          webhookHttpClient: MockClient((http.Request request) async {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            webhookStatuses.add(body['status'] as String);
            return http.Response('ok', 200);
          }),
        );
        final worker = harness.buildWorker(sabnzbdClient: sabClient);

        harness.insertRequest(
          remoteRequestId: 'req_cancel_fail',
          externalId: 'RJ777777',
          title: 'Cancel Fail',
          status: 'downloading',
          progressPercent: 10,
        );
        db.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_cancel_fail',
            'request': <String, Object?>{
              'externalId': 'RJ777777',
              'title': 'Cancel Fail',
              'requestedBy': 'tester',
            },
            'pollCount': 0,
          },
          maxAttempts: 60,
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(db.requests.findById('req_cancel_fail')!.status, 'cancelled');
        expect(webhookStatuses, isNot(contains('failed')));
      },
    );
  });
}
