import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr/inkarr.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import 'packaging_test_fixtures.dart';
import 'test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('inkarr_worker_test_');
  });

  group('JobWorker quotas, downloads, cancellation, and extension fulfillment', () {
    test('enforces cumulative multi-archive file count quotas through poll_download vertical slice', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final releaseDir = Directory(
        path.join(dataDir.path, 'downloads', 'quota-release'),
      );
      await releaseDir.create(recursive: true);
      final archive1 = File(path.join(releaseDir.path, 'vol1.zip'));
      final archive2 = File(path.join(releaseDir.path, 'vol2.zip'));
      await archive1.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('01.jpg', jpegBytes))
            ..addFile(ArchiveFile.bytes('02.jpg', jpegBytes)),
        ),
      );
      await archive2.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('01.png', pngBytes))
            ..addFile(ArchiveFile.bytes('02.png', pngBytes)),
        ),
      );

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-quota',
                    'name': 'Quota Release',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': 'downloads/quota-release',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        sabnzbdClient: sabClient,
        archiveQuotas: const ArchiveQuotas(maxFiles: 3),
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_quota',
          providerId: 'local',
          externalId: 'QUOTA-1',
          title: 'Quota Release',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final quotaJob = db.jobs.enqueue(
        jobType: 'poll_download',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_quota',
          'downloadId': 'nzo-quota',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'QUOTA-1',
            'title': 'Quota Release',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == quotaJob.id).status,
        'failed',
      );
      expect(db.requests.findById('req_quota')!.status, 'failed');
      expect(db.works.findByKey('local', 'QUOTA-1'), isNull);
    });

    test('rejects symlink segments before RemotePathMapper resolution during poll_download', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final downloadsDir = Directory(path.join(dataDir.path, 'downloads'));
      await downloadsDir.create(recursive: true);
      final targetDir = Directory(path.join(downloadsDir.path, 'real'));
      await targetDir.create(recursive: true);
      final linkPath = path.join(downloadsDir.path, 'sym');
      try {
        await Link(linkPath).create(targetDir.path);
      } on FileSystemException {
        return;
      }

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-sym',
                    'name': 'Symlink Release',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': '/downloads/sym/work',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        sabnzbdClient: sabClient,
        remotePathMapper: RemotePathMapper(
          mappings: const <RemotePathMapping>[
            RemotePathMapping(
              host: 'sabnzbd',
              remotePrefix: '/downloads',
              localPrefix: 'downloads',
            ),
          ],
          allowedLocalRoot: dataDir,
        ),
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_sym',
          providerId: 'local',
          externalId: 'SYM-1',
          title: 'Symlink Release',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final symJob = db.jobs.enqueue(
        jobType: 'poll_download',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_sym',
          'downloadId': 'nzo-sym',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'SYM-1',
            'title': 'Symlink Release',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == symJob.id).status,
        'failed',
      );
      expect(db.requests.findById('req_sym')!.status, 'failed');
    });

    test('recovers interrupted jobs, reschedules in place, passes jpProxyPolicy on fetchMedia, and protects multi-chapter isOneshot', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);

      final retryable = db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{'remoteRequestId': 'r1'},
        maxAttempts: 3,
      );
      db.jobs.claimNextDue();
      final exhausted = db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{'remoteRequestId': 'r2'},
        maxAttempts: 1,
      );
      db.jobs.claimNextDue();
      expect(db.jobs.recoverInterruptedJobs(), 2);
      final jobsAfterRecover = db.jobs.listRecent();
      expect(
        jobsAfterRecover.firstWhere((job) => job.id == retryable.id).status,
        'pending',
      );
      expect(
        jobsAfterRecover.firstWhere((job) => job.id == exhausted.id).status,
        'failed',
      );

      db.jobs.rescheduleWithPayload(
        retryable.id,
        payload: const <String, Object?>{
          'remoteRequestId': 'r1',
          'pollCount': 4,
        },
        nextRunAt: fixedTestUtcNow.add(const Duration(minutes: 5)),
      );
      final rescheduled = db.jobs.listRecent().firstWhere(
        (job) => job.id == retryable.id,
      );
      expect(rescheduled.attempts, 0);
      expect(rescheduled.payload['pollCount'], 4);

      final dataDir = Directory(path.join(tempDir.path, 'data_ext'));
      final extDir = Directory(path.join(tempDir.path, 'ext_dir'));
      await extDir.create(recursive: true);
      final artifactFile = File(path.join(extDir.path, 'reader.aix'));
      await artifactFile.writeAsBytes(<int>[4, 5, 6]);
      final extSha = sha256.convert(<int>[4, 5, 6]).toString();

      final extDb = InkarrDatabase.inMemory();
      addTearDown(extDb.close);
      extDb.extensions.upsertDiscoveredExtension(
        repoId: 'repo-1',
        entry: DiscoveredExtensionInput(
          id: 'reader-ext',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Reader Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/reader.aix',
          sha256: extSha,
          languages: const <String>['en'],
          contentRating: 'mature',
        ),
      );
      extDb.extensions.setInstalledArtifact(
        id: 'reader-ext',
        artifactPath: artifactFile.path,
      );
      extDb.extensions.approveExtension('reader-ext', extSha);

      final capturedPagesPayloads = <Map<String, Object?>>[];
      Map<String, Object?>? capturedMediaPayload;
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
          switch (request.url.path) {
            case '/rpc/v1/artifacts/stage':
              return http.Response(
                jsonEncode(<String, Object?>{
                  'stagedId': 'st-pages',
                  'sha256': extSha,
                  'sizeBytes': 3,
                }),
                200,
              );
            case '/rpc/v1/sessions/item':
              return http.Response(
                jsonEncode(const <String, Object?>{
                  'detail': <String, Object?>{
                    'providerId': 'reader-ext',
                    'externalId': 'series-1',
                    'title': 'Two Chapter Series',
                    'creators': <String>['Artist One'],
                    'tags': <String>['drama'],
                    'contentRating': 'mature',
                    'metrics': <String, Object?>{},
                  },
                  'context': <String, Object?>{'itemToken': 'tok-item'},
                  'chapters': <Map<String, Object?>>[
                    <String, Object?>{
                      'chapterId': 'ch-1',
                      'sourceOrder': 1,
                      'title': 'Chapter 1',
                      'chapterNumber': 1,
                      'url': 'https://source.example.com/series-1/ch-1',
                      'context': <String, Object?>{'chapterToken': 'tok-ch'},
                    },
                    <String, Object?>{
                      'chapterId': 'ch-2',
                      'sourceOrder': 2,
                      'title': 'Chapter 2',
                      'chapterNumber': 2,
                    },
                  ],
                }),
                200,
              );
            case '/rpc/v1/sessions/pages':
              capturedPagesPayloads.add(
                jsonDecode(request.body) as Map<String, Object?>,
              );
              return http.Response(
                jsonEncode(<String, Object?>{
                  'pages': <Map<String, Object?>>[
                    <String, Object?>{
                      'index': 0,
                      'base64Data': base64Encode(jpegBytes),
                    },
                    <String, Object?>{
                      'index': 1,
                      'imageUrl': 'https://cdn.example.com/page2.png',
                    },
                  ],
                }),
                200,
              );
            case '/rpc/v1/media/stream':
              capturedMediaPayload =
                  jsonDecode(request.body) as Map<String, Object?>;
              final framedBytes = <int>[
                for (final frame in encodeMediaStreamDataFrames(pngBytes))
                  ...frame,
                ...encodeMediaStreamEndFrame(pngBytes.length),
              ];
              return http.Response.bytes(
                framedBytes,
                200,
                headers: <String, String>{
                  'content-type': 'application/octet-stream',
                  'x-media-content-type': 'image/png',
                  mediaStreamFramingHeader: mediaStreamFramingVersion,
                  mediaStreamContentLengthHeader: '${pngBytes.length}',
                },
              );
            default:
              return http.Response('unexpected', 404);
          }
        }),
      );
      addTearDown(runnerClient.close);

      final libraryService = buildTestLibraryService(
        database: extDb,
        dataDirectory: dataDir,
      );
      final worker = JobWorker(
        database: extDb,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: extDb,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      extDb.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_pages',
          providerId: 'reader-ext',
          externalId: 'series-1',
          title: 'Two Chapter Series',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      extDb.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_pages',
          'request': <String, Object?>{
            'providerId': 'reader-ext',
            'externalId': 'series-1',
            'title': 'Two Chapter Series',
            'requestedBy': 'tester',
            'options': <String, Object?>{'isOneshot': true},
          },
        },
      );

      expect(await worker.processNextAvailable(), isTrue);
      expect(capturedPagesPayloads, hasLength(2));
      expect(capturedPagesPayloads[0]['chapterId'], 'ch-1');
      expect(capturedPagesPayloads[0]['chapterTitle'], 'Chapter 1');
      expect(
        capturedPagesPayloads[0]['chapterUrl'],
        'https://source.example.com/series-1/ch-1',
      );
      expect(capturedPagesPayloads[0]['itemContext'], <String, Object?>{
        'itemToken': 'tok-item',
      });
      expect(capturedPagesPayloads[0]['chapterContext'], <String, Object?>{
        'chapterToken': 'tok-ch',
      });
      expect(capturedPagesPayloads[1]['chapterId'], 'ch-2');
      expect(capturedPagesPayloads[1]['chapterUrl'], isNull);
      expect(
        capturedMediaPayload?['jpProxyPolicy'],
        JpProxyPolicy.fallback403451.wireValue,
      );
      final completed = extDb.requests.findById('req_pages')!;
      expect(completed.status, 'completed');
      final work = extDb.works.findByKey('reader-ext', 'series-1')!;
      expect(work.chapterCount, 2);
      expect(work.pageCount, 4);
      expect(work.isAdult, isTrue);
      expect(work.relativePath, startsWith('manga/'));
      final cbzFiles = await libraryService.cbzPackager.resolveWorkCbzFiles(
        work,
      );
      expect(cbzFiles, hasLength(2));
    });

    test('terminates on SABnzbd failed and qBittorrent error/missingFiles, and throttles unchanged qBittorrent progress', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'dl_fail_data'));
      final webhooks = <Map<String, Object?>>[];
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: 'https://uniseerr.example.com/webhook',
        webhookSecret: 'secret-hmac',
        instanceId: 'inkarr',
        httpClient: MockClient((http.Request request) async {
          webhooks.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('', 200);
        }),
      );
      addTearDown(webhookDispatcher.close);

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-failed',
                    'name': 'Bad NZB',
                    'category': 'manga',
                    'status': 'Failed',
                    'fail_message': 'CRC error',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      var qbState = 'error';
      var qbProgress = 0.25;
      final qbClient = QbittorrentClient(
        baseUrl: 'http://qb.local:8080',
        username: 'admin',
        password: 'pw',
        httpClient: MockClient((http.Request request) async {
          if (request.url.path.endsWith('/auth/login')) {
            return http.Response(
              'Ok.',
              200,
              headers: const <String, String>{'set-cookie': 'SID=abc; Path=/'},
            );
          }
          return http.Response(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'hash': 'hash-err',
                'name': 'Broken Torrent',
                'category': 'manga',
                'state': qbState,
                'progress': qbProgress,
                'content_path': '',
              },
            ]),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(qbClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_dl')),
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: webhookDispatcher,
        sabnzbdClient: sabClient,
        qbittorrentClient: qbClient,
        downloadPollDelay: Duration.zero,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_sab_fail',
          providerId: 'local',
          externalId: 'SAB-1',
          title: 'Bad NZB',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 10,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final sabJob = db.jobs.enqueue(
        jobType: 'poll_download',
        maxAttempts: 5,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_sab_fail',
          'downloadId': 'nzo-failed',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'SAB-1',
            'title': 'Bad NZB',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final failedSabJob = db.jobs.listRecent().firstWhere(
        (j) => j.id == sabJob.id,
      );
      expect(failedSabJob.status, 'failed');
      expect(failedSabJob.attempts, 1);
      expect(db.requests.findById('req_sab_fail')!.status, 'failed');

      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_qb_err',
          providerId: 'local',
          externalId: 'QB-1',
          title: 'Broken Torrent',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 10,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final qbErrJob = db.jobs.enqueue(
        jobType: 'poll_download',
        maxAttempts: 5,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_qb_err',
          'downloadId': 'hash-err',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'QB-1',
            'title': 'Broken Torrent',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == qbErrJob.id).attempts,
        1,
      );
      expect(db.requests.findById('req_qb_err')!.status, 'failed');

      // Progress throttling: two identical polls emit only one progress webhook.
      qbState = 'downloading';
      qbProgress = 0.5;
      webhooks.clear();
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_qb_prog',
          providerId: 'local',
          externalId: 'QB-2',
          title: 'Progress Torrent',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 10,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        maxAttempts: 5,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_qb_prog',
          'downloadId': 'hash-err',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'QB-2',
            'title': 'Progress Torrent',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(webhooks, hasLength(1));
      expect(await worker.processNextAvailable(), isTrue);
      expect(webhooks, hasLength(1));
    });

    test('fails terminally on releaseOverride without Prowlarr and cancels after grabbed webhook', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'override_data'));
      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);

      final workerWithoutProwlarr = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_ovr')),
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_no_prowlarr',
          providerId: 'local',
          externalId: 'OVR-1',
          title: 'Override Without Prowlarr',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final ovrJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 3,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_no_prowlarr',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'OVR-1',
            'title': 'Override Without Prowlarr',
            'requestedBy': 'tester',
            'releaseOverride': <String, Object?>{
              'guid': 'nzb-1',
              'indexerId': 1,
            },
          },
        },
      );
      expect(await workerWithoutProwlarr.processNextAvailable(), isTrue);
      final finishedOvr = db.jobs.listRecent().firstWhere(
        (j) => j.id == ovrJob.id,
      );
      expect(finishedOvr.status, 'failed');
      expect(finishedOvr.attempts, 1);
      expect(
        finishedOvr.lastError,
        contains('Release override requires Prowlarr'),
      );

      // Cancel during the "Release grabbed" webhook prevents poll_download enqueue.
      final prowlarrClient = ProwlarrClient(
        baseUrl: 'http://prowlarr.local:9696',
        apiKey: 'prowlarr-key',
        httpClient: MockClient((_) async => http.Response('', 200)),
      );
      addTearDown(prowlarrClient.close);
      final cancelDispatcher = WebhookDispatcher(
        webhookUrl: 'https://uniseerr.example.com/webhook',
        webhookSecret: 'secret-hmac',
        instanceId: 'inkarr',
        httpClient: MockClient((_) async {
          db.requests.updateProgress(
            remoteRequestId: 'req_cancel_grab',
            status: 'cancelled',
            progressPercent: 10,
            stage: 'cancelled',
          );
          return http.Response('', 200);
        }),
      );
      addTearDown(cancelDispatcher.close);

      final workerWithProwlarr = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_ovr2')),
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: cancelDispatcher,
        prowlarrClient: prowlarrClient,
      );
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_cancel_grab',
          providerId: 'local',
          externalId: 'OVR-2',
          title: 'Cancel After Grab',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancel_grab',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'OVR-2',
            'title': 'Cancel After Grab',
            'requestedBy': 'tester',
            'releaseOverride': <String, Object?>{
              'guid': 'nzb-2',
              'indexerId': 1,
            },
          },
        },
      );
      expect(await workerWithProwlarr.processNextAvailable(), isTrue);
      expect(
        db.jobs.listRecent().where((job) => job.jobType == 'poll_download'),
        isEmpty,
      );
    });

    test('triggers non-fatal composite-key AniList auto-hydration and enforces cancel guard during _importCompletedDownload', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);

      final dataDir = Directory(path.join(tempDir.path, 'auto_hydrate_data'));
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      final downloadsDir = Directory(path.join(dataDir.path, 'downloads'));
      final srcDir = Directory(path.join(dataDir.path, 'src_composite'));
      await downloadsDir.create(recursive: true);
      await srcDir.create(recursive: true);
      await File(path.join(srcDir.path, '0001.jpg')).writeAsBytes(jpegBytes);

      final cancelCbz = File(path.join(downloadsDir.path, 'cancel_import.cbz'));
      await cancelCbz.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
        ),
      );

      // Seed a newer work under a different provider sharing the same externalId.
      final olderTime = formatSqliteUtcTimestamp(
        fixedTestUtcNow.subtract(const Duration(hours: 1)),
      );
      final newerTime = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.works.upsert(
        MangaWorkRecord(
          externalId: 'SHARED-1',
          providerId: 'provider-other',
          canonicalIds: const <String, String>{},
          title: 'Other Provider Work',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/other',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: newerTime,
        ),
      );

      final aniListClient = AniListClient(
        httpClient: MockClient((http.Request request) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Page': <String, Object?>{
                  'media': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 555,
                      'isAdult': false,
                      'siteUrl': 'https://anilist.co/manga/555',
                      'countryOfOrigin': 'JP',
                      'title': const <String, Object?>{
                        'english': 'Auto Hydrated Title',
                      },
                      'genres': const <String>['Sci-Fi'],
                    },
                  ],
                },
              },
            }),
            200,
          );
        }),
      );
      addTearDown(aniListClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final extensionService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'ext_auto')),
        runnerClient: runnerClient,
      );
      addTearDown(extensionService.close);
      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final hydrator = MetadataHydrator(
        database: db,
        cbzPackager: libraryService.cbzPackager,
        aniListClient: aniListClient,
        extensionService: extensionService,
        runnerClient: runnerClient,
        komgaNotifier: libraryService.komgaNotifier,
      );
      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-cancel-import',
                    'name': 'Cancel Import',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': 'downloads/cancel_import.cbz',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      final cancelDuringImportDispatcher = WebhookDispatcher(
        webhookUrl: 'https://uniseerr.example.com/webhook',
        webhookSecret: 'secret-hmac',
        instanceId: 'inkarr',
        httpClient: MockClient((http.Request request) async {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          if (payload['remoteRequestId'] == 'req_cancel_import' &&
              payload['stage'] == 'importing') {
            db.requests.updateProgress(
              remoteRequestId: 'req_cancel_import',
              status: 'cancelled',
              progressPercent: 80,
              stage: 'cancelled',
            );
          }
          return http.Response('', 200);
        }),
      );
      addTearDown(cancelDuringImportDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extensionService,
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: cancelDuringImportDispatcher,
        metadataHydrator: hydrator,
        anilistEnabled: true,
        sabnzbdClient: sabClient,
      );

      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_composite',
          providerId: 'provider-a',
          externalId: 'SHARED-1',
          title: 'Provider A Work',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: olderTime,
          updatedAt: olderTime,
        ),
      );
      db.jobs.enqueue(
        jobType: 'import_directory',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_composite',
          'sourcePath': 'src_composite',
          'request': <String, Object?>{
            'providerId': 'provider-a',
            'externalId': 'SHARED-1',
            'title': 'Provider A Work',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.works.findByKey('provider-a', 'SHARED-1')!.canonicalIds['anilist'],
        '555',
      );
      expect(
        db.works
            .findByKey('provider-other', 'SHARED-1')!
            .canonicalIds['anilist'],
        isNull,
      );

      // Cancelling during _importCompletedDownload prevents promoting a CBZ.
      final beforeFiles = await doujinshiDir.list().toList();
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_cancel_import',
          providerId: 'local',
          externalId: 'CANCEL-IMP-1',
          title: 'Cancel Import',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: newerTime,
          updatedAt: newerTime,
        ),
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancel_import',
          'downloadId': 'nzo-cancel-import',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'CANCEL-IMP-1',
            'title': 'Cancel Import',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_cancel_import')!.status, 'cancelled');
      expect(await doujinshiDir.list().toList(), hasLength(beforeFiles.length));
      expect(db.works.findByKey('local', 'CANCEL-IMP-1'), isNull);
      expect(mangaDir.path, isNotEmpty);
    });

    test('rejects downloaded CBZ containing spoofed HTML image and routes valid series CBZ to mangaDir', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'cbz_dl_data'));
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      final downloadsDir = Directory(path.join(dataDir.path, 'downloads'));
      await downloadsDir.create(recursive: true);

      final spoofedCbz = File(path.join(downloadsDir.path, 'spoofed.cbz'));
      await spoofedCbz.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(
            ArchiveFile.string(
              '0001.jpg',
              '<html><script>alert(1)</script></html>',
            ),
          ),
        ),
      );
      final validCbz = File(path.join(downloadsDir.path, 'valid_series.cbz'));
      await validCbz.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
        ),
      );

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-spoof',
                    'name': 'Spoofed Release',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': 'downloads/spoofed.cbz',
                  },
                  <String, Object?>{
                    'nzo_id': 'nzo-valid',
                    'name': 'Valid Series Release',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': 'downloads/valid_series.cbz',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_cbz')),
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
        sabnzbdClient: sabClient,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_spoof',
          providerId: 'local',
          externalId: 'SPOOF-1',
          title: 'Spoofed Release',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final spoofJob = db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_spoof',
          'downloadId': 'nzo-spoof',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'SPOOF-1',
            'title': 'Spoofed Release',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_spoof')!.status, 'failed');
      expect(
        db.jobs.listRecent().firstWhere((job) => job.id == spoofJob.id).status,
        'failed',
      );
      expect(await doujinshiDir.exists(), isFalse);
      expect(await mangaDir.exists(), isFalse);

      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_valid_series',
          providerId: 'local',
          externalId: 'SERIES-1',
          title: 'Valid Series',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_valid_series',
          'downloadId': 'nzo-valid',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'SERIES-1',
            'title': 'Valid Series',
            'requestedBy': 'tester',
            'options': <String, Object?>{'isOneshot': false},
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_valid_series')!.status, 'completed');
      final work = db.works.findByKey('local', 'SERIES-1')!;
      expect(work.relativePath, startsWith('manga/'));
      expect(await doujinshiDir.exists(), isFalse);
    });

    test('terminal auth/conflict errors fail immediately and cleanupAbandonedStaging preserves active requests', () async {
      final dataDir = Directory(path.join(tempDir.path, 'term_data'));
      final downloadsDir = Directory(path.join(dataDir.path, '.downloads'));
      final activeDir = Directory(path.join(downloadsDir.path, 'req_active'));
      final staleDir = Directory(path.join(downloadsDir.path, 'req_done'));
      final staleExtractDir = Directory(
        path.join(downloadsDir.path, 'req_missing-extract'),
      );
      await activeDir.create(recursive: true);
      await staleDir.create(recursive: true);
      await staleExtractDir.create(recursive: true);

      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);
      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests
        ..insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_active',
            providerId: 'local',
            externalId: 'ACTIVE-1',
            title: 'Active',
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 25,
            stage: 'downloading',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        )
        ..insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_done',
            providerId: 'local',
            externalId: 'DONE-1',
            title: 'Done',
            requestedBy: 'tester',
            status: 'completed',
            progressPercent: 100,
            stage: 'completed',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        )
        ..insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_unauth',
            providerId: 'local',
            externalId: 'UNAUTH-1',
            title: 'Unauth',
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_term')),
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
      );

      final removed = await worker.cleanupAbandonedStaging();
      expect(removed, 2);
      expect(await activeDir.exists(), isTrue);
      expect(await staleDir.exists(), isFalse);
      expect(await staleExtractDir.exists(), isFalse);

      final job = db.jobs.enqueue(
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
      expect(await worker.processNextAvailable(), isTrue);
      final updatedJob = db.jobs.listRecent().firstWhere((j) => j.id == job.id);
      expect(updatedJob.status, 'failed');
      expect(updatedJob.attempts, 1);
      expect(db.requests.findById('req_unauth')!.status, 'failed');
    });

    test('does not overwrite cancelled jobs in repository or after mid-execution cancel', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);

      final queuedJob = db.jobs.enqueue(
        jobType: 'import_directory',
        payload: const <String, Object?>{'remoteRequestId': 'req_cancel_repo'},
      );
      db.jobs.cancelForRequest('req_cancel_repo');
      db.jobs.markCompleted(queuedJob.id);
      expect(
        db.jobs.listRecent().firstWhere((job) => job.id == queuedJob.id).status,
        'cancelled',
      );
      db.jobs.markFailed(queuedJob.id, 'boom');
      expect(
        db.jobs.listRecent().firstWhere((job) => job.id == queuedJob.id).status,
        'cancelled',
      );
      db.jobs.reschedule(
        id: queuedJob.id,
        nextRunAt: fixedTestUtcNow.add(const Duration(minutes: 1)),
        error: 'retry-should-not-resurrect',
      );
      expect(
        db.jobs.listRecent().firstWhere((job) => job.id == queuedJob.id).status,
        'cancelled',
      );
      db.jobs.rescheduleWithPayload(
        queuedJob.id,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancel_repo',
          'resurrected': true,
        },
        nextRunAt: fixedTestUtcNow.add(const Duration(minutes: 1)),
      );
      final stillCancelled = db.jobs.listRecent().firstWhere(
        (job) => job.id == queuedJob.id,
      );
      expect(stillCancelled.status, 'cancelled');
      expect(stillCancelled.payload['resurrected'], isNull);

      final dataDir = Directory(path.join(tempDir.path, 'cancel_data'));
      final extDir = Directory(path.join(tempDir.path, 'cancel_ext'));
      await extDir.create(recursive: true);
      final artifact = File(path.join(extDir.path, 'cancel.aix'));
      await artifact.writeAsBytes(<int>[7, 8, 9]);
      final sha = sha256.convert(<int>[7, 8, 9]).toString();

      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-1',
        entry: DiscoveredExtensionInput(
          id: 'cancel-ext',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Cancel Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/cancel.aix',
          sha256: sha,
          languages: const <String>['en'],
          contentRating: 'safe',
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'cancel-ext',
        artifactPath: artifact.path,
      );
      db.extensions.approveExtension('cancel-ext', sha);

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-cancel',
                'sha256': sha,
                'sizeBytes': 3,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/item') {
            db.requests.updateProgress(
              remoteRequestId: 'req_mid_cancel',
              status: 'cancelled',
              progressPercent: 10,
              stage: 'cancelled',
            );
            return http.Response(
              jsonEncode(const <String, Object?>{
                'detail': <String, Object?>{
                  'providerId': 'cancel-ext',
                  'externalId': 'm-cancel',
                  'title': 'Cancelled Work',
                  'creators': <String>[],
                  'tags': <String>[],
                  'contentRating': 'safe',
                  'metrics': <String, Object?>{},
                },
                'chapters': <Object?>[],
              }),
              200,
            );
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_mid_cancel',
          providerId: 'cancel-ext',
          externalId: 'm-cancel',
          title: 'Cancelled Work',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final midCancelJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_mid_cancel',
          'request': <String, Object?>{
            'providerId': 'cancel-ext',
            'externalId': 'm-cancel',
            'title': 'Cancelled Work',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_mid_cancel')!.status, 'cancelled');
      expect(
        db.jobs
            .listRecent()
            .firstWhere((job) => job.id == midCancelJob.id)
            .status,
        'cancelled',
      );
    });

    test('triggers non-fatal AniList auto-hydration by default and honors explicit false opt-out', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);

      final dataDir = Directory(
        path.join(tempDir.path, 'auto_hydrate_opt_out_data'),
      );
      final srcOk = Directory(path.join(dataDir.path, 'src_ok'));
      final srcFail = Directory(path.join(dataDir.path, 'src_fail'));
      final srcOptOut = Directory(path.join(dataDir.path, 'src_opt_out'));
      await srcOk.create(recursive: true);
      await srcFail.create(recursive: true);
      await srcOptOut.create(recursive: true);
      await File(path.join(srcOk.path, '0001.jpg')).writeAsBytes(jpegBytes);
      await File(path.join(srcFail.path, '0001.jpg')).writeAsBytes(jpegBytes);
      await File(path.join(srcOptOut.path, '0001.jpg')).writeAsBytes(jpegBytes);

      var failAniList = false;
      var aniListCalls = 0;
      final aniListClient = AniListClient(
        httpClient: MockClient((http.Request request) async {
          aniListCalls += 1;
          if (failAniList) {
            return http.Response('upstream error', 500);
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Page': <String, Object?>{
                  'media': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 555,
                      'isAdult': false,
                      'siteUrl': 'https://anilist.co/manga/555',
                      'countryOfOrigin': 'JP',
                      'title': const <String, Object?>{
                        'english': 'Auto Hydrated Title',
                      },
                      'genres': const <String>['Sci-Fi'],
                    },
                  ],
                },
              },
            }),
            200,
          );
        }),
      );
      addTearDown(aniListClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final extensionService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'ext_ah')),
        runnerClient: runnerClient,
      );
      addTearDown(extensionService.close);
      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final hydrator = MetadataHydrator(
        database: db,
        cbzPackager: libraryService.cbzPackager,
        aniListClient: aniListClient,
        extensionService: extensionService,
        runnerClient: runnerClient,
        komgaNotifier: libraryService.komgaNotifier,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extensionService,
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
        metadataHydrator: hydrator,
        anilistEnabled: true,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_auto_ok',
          providerId: 'local',
          externalId: 'AUTO-1',
          title: 'Raw Title',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'import_directory',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_auto_ok',
          'sourcePath': 'src_ok',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'AUTO-1',
            'title': 'Raw Title',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_auto_ok')!.status, 'completed');
      final hydratedWork = db.works.findByKey('local', 'AUTO-1')!;
      expect(hydratedWork.title, 'Auto Hydrated Title');
      expect(hydratedWork.canonicalIds['anilist'], '555');

      failAniList = true;
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_auto_fail',
          providerId: 'local',
          externalId: 'AUTO-2',
          title: 'Survives Failure',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'import_directory',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_auto_fail',
          'sourcePath': 'src_fail',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'AUTO-2',
            'title': 'Survives Failure',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final failedHydrateReq = db.requests.findById('req_auto_fail')!;
      expect(failedHydrateReq.status, 'completed');
      expect(
        failedHydrateReq.message,
        contains('AniList auto-hydration skipped'),
      );

      final callsBeforeOptOut = aniListCalls;
      db.settings.setMany(const <String, String>{
        'autoHydrateAniList': 'false',
      });
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_auto_opt_out',
          providerId: 'local',
          externalId: 'AUTO-3',
          title: 'Opted Out Title',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'import_directory',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_auto_opt_out',
          'sourcePath': 'src_opt_out',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'AUTO-3',
            'title': 'Opted Out Title',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_auto_opt_out')!.status, 'completed');
      expect(aniListCalls, callsBeforeOptOut);
      expect(db.works.findByKey('local', 'AUTO-3')!.title, 'Opted Out Title');
    });

    test('extracts volume archives even when cover.jpg sits in the same download directory', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'cover_and_vols_data'));
      final releaseDir = Directory(
        path.join(dataDir.path, 'downloads', 'MultiVolumeRelease'),
      );
      await releaseDir.create(recursive: true);

      await File(path.join(releaseDir.path, 'cover.jpg'))
          .writeAsBytes(jpegBytes);
      await File(path.join(releaseDir.path, 'Vol01.cbz')).writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
            ..addFile(ArchiveFile.bytes('0002.png', pngBytes)),
        ),
      );
      await File(path.join(releaseDir.path, 'Vol02.cbz')).writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
        ),
      );

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-multivol',
                    'name': 'Multi Volume Release',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': 'downloads/MultiVolumeRelease',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_mv')),
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
        sabnzbdClient: sabClient,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_multivol',
          providerId: 'local',
          externalId: 'MULTIVOL-1',
          title: 'Multi Volume Release',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_multivol',
          'downloadId': 'nzo-multivol',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'MULTIVOL-1',
            'title': 'Multi Volume Release',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_multivol')!.status, 'completed');
      final work = db.works.findByKey('local', 'MULTIVOL-1')!;
      expect(work.pageCount, 3);
    });

    test('disambiguates duplicate chapter labels and keeps single-chapter grab of multi-chapter series out of doujinshi', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'dup_ch_data'));
      final extDir = Directory(path.join(tempDir.path, 'dup_ch_ext'));
      await extDir.create(recursive: true);
      final artifact = File(path.join(extDir.path, 'dup.aix'));
      await artifact.writeAsBytes(<int>[1, 2, 3]);
      final sha = sha256.convert(<int>[1, 2, 3]).toString();

      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-dup',
        entry: DiscoveredExtensionInput(
          id: 'dup-ext',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Dup Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/dup.aix',
          sha256: sha,
          languages: const <String>['en'],
          contentRating: 'safe',
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'dup-ext',
        artifactPath: artifact.path,
      );
      db.extensions.approveExtension('dup-ext', sha);

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
          switch (request.url.path) {
            case '/rpc/v1/artifacts/stage':
              return http.Response(
                jsonEncode(<String, Object?>{
                  'stagedId': 'st-dup',
                  'sha256': sha,
                  'sizeBytes': 3,
                }),
                200,
              );
            case '/rpc/v1/sessions/item':
              return http.Response(
                jsonEncode(const <String, Object?>{
                  'detail': <String, Object?>{
                    'providerId': 'dup-ext',
                    'externalId': 'dup-series',
                    'title': 'Duplicate Label Series',
                    'creators': <String>['Author'],
                    'tags': <String>[],
                    'contentRating': 'safe',
                    'metrics': <String, Object?>{},
                  },
                  'chapters': <Map<String, Object?>>[
                    <String, Object?>{
                      'chapterId': 'ch-1a',
                      'sourceOrder': 1,
                      'title': 'Special',
                      'chapterNumber': 1,
                    },
                    <String, Object?>{
                      'chapterId': 'ch-1b',
                      'sourceOrder': 2,
                      'title': 'Special',
                      'chapterNumber': 1,
                    },
                  ],
                }),
                200,
              );
            case '/rpc/v1/sessions/pages':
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
              );
            default:
              return http.Response('unexpected', 404);
          }
        }),
      );
      addTearDown(runnerClient.close);

      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_dup_all',
          providerId: 'dup-ext',
          externalId: 'dup-series',
          title: 'Duplicate Label Series',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_dup_all',
          'request': <String, Object?>{
            'providerId': 'dup-ext',
            'externalId': 'dup-series',
            'title': 'Duplicate Label Series',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final allWork = db.works.findByKey('dup-ext', 'dup-series')!;
      expect(allWork.chapterCount, 2);
      final cbzFiles = await libraryService.cbzPackager.resolveWorkCbzFiles(
        allWork,
      );
      expect(cbzFiles, hasLength(2));

      // Grabbing a single chapterId from a 2-chapter series stays under manga/.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_single_ch',
          providerId: 'dup-ext',
          externalId: 'single-ch-series',
          title: 'Single Chapter Grab',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_single_ch',
          'request': <String, Object?>{
            'providerId': 'dup-ext',
            'externalId': 'single-ch-series',
            'title': 'Single Chapter Grab',
            'requestedBy': 'tester',
            'options': <String, Object?>{'chapterId': 'ch-1a'},
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final singleWork = db.works.findByKey('dup-ext', 'single-ch-series')!;
      expect(singleWork.relativePath, startsWith('manga/'));
    });

    test('stop() waits for startup cleanupAbandonedStaging and downgrades clean beforePublish cancellation logs', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'stop_cleanup_data'));
      final downloadsRoot = Directory(path.join(dataDir.path, '.downloads'));
      for (var i = 0; i < 4; i++) {
        await Directory(path.join(downloadsRoot.path, 'stale-$i'))
            .create(recursive: true);
      }

      final warnings = <String>[];
      final logger = Logger('inkarr.worker.test');
      final logSub = logger.onRecord.listen((record) {
        if (record.level >= Level.WARNING) {
          warnings.add(record.message);
        }
      });
      addTearDown(logSub.cancel);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_stop')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        logger: logger,
        clock: () => fixedTestUtcNow,
      );

      worker.start();
      await worker.stop();
      // Stopping immediately must wait cleanly for startup cleanup and bail out
      // without throwing or leaking pending futures.
      expect(await worker.cleanupAbandonedStaging(), 0);

      final srcCancel = Directory(path.join(dataDir.path, 'src_warn_cancel'));
      await srcCancel.create(recursive: true);
      await File(path.join(srcCancel.path, '0001.jpg')).writeAsBytes(jpegBytes);
      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_clean_cancel',
          providerId: 'local',
          externalId: 'CLEAN-CANCEL-1',
          title: 'Clean Cancel',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final cancelDispatcher = WebhookDispatcher(
        webhookUrl: 'https://uniseerr.example.com/webhook',
        webhookSecret: 'secret-hmac',
        instanceId: 'inkarr',
        clock: () => fixedTestUtcNow,
        httpClient: MockClient((http.Request request) async {
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          if (payload['stage'] == 'importing') {
            db.requests.updateProgress(
              remoteRequestId: 'req_clean_cancel',
              status: 'cancelled',
              progressPercent: 80,
              stage: 'cancelled',
            );
          }
          return http.Response('', 200);
        }),
      );
      addTearDown(cancelDispatcher.close);

      final cancelWorker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_c2')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: cancelDispatcher,
        logger: logger,
        clock: () => fixedTestUtcNow,
      );
      db.jobs.enqueue(
        jobType: 'import_directory',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_clean_cancel',
          'sourcePath': 'src_warn_cancel',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'CLEAN-CANCEL-1',
            'title': 'Clean Cancel',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await cancelWorker.processNextAvailable(), isTrue);
      expect(warnings, isEmpty);
    });

    test('disambiguates >156-byte CJK and punctuation-differing duplicate chapter labels into distinct CBZ files', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'cjk_dup_data'));
      final extDir = Directory(path.join(tempDir.path, 'cjk_dup_ext'));
      await extDir.create(recursive: true);
      final artifactFile = File(path.join(extDir.path, 'cjk-ext.aix'));
      await artifactFile.writeAsBytes(const <int>[7, 8, 9]);
      final extSha = sha256.convert(const <int>[7, 8, 9]).toString();

      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-cjk',
        entry: DiscoveredExtensionInput(
          id: 'cjk-ext',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'CJK Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/cjk.aix',
          sha256: extSha,
          languages: const <String>['ja'],
          contentRating: 'safe',
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'cjk-ext',
        artifactPath: artifactFile.path,
      );
      db.extensions.approveExtension('cjk-ext', extSha);

      final longCjkTitle = 'あ' * 60; // 180 UTF-8 bytes
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
          switch (request.url.path) {
            case '/rpc/v1/artifacts/stage':
              return http.Response(
                jsonEncode(<String, Object?>{
                  'stagedId': 'st-cjk',
                  'sha256': extSha,
                  'sizeBytes': 3,
                }),
                200,
              );
            case '/rpc/v1/sessions/item':
              return http.Response(
                jsonEncode(<String, Object?>{
                  'detail': const <String, Object?>{
                    'providerId': 'cjk-ext',
                    'externalId': 'cjk-series',
                    'title': 'Duplicate Label Series',
                    'creators': <String>[],
                    'tags': <String>[],
                    'contentRating': 'safe',
                    'metrics': <String, Object?>{},
                  },
                  'chapters': <Map<String, Object?>>[
                    <String, Object?>{
                      'chapterId': 'cjk-1',
                      'sourceOrder': 1,
                      'title': longCjkTitle,
                      'chapterNumber': 1,
                    },
                    <String, Object?>{
                      'chapterId': 'cjk-2',
                      'sourceOrder': 2,
                      'title': longCjkTitle,
                      'chapterNumber': 1,
                    },
                    <String, Object?>{
                      'chapterId': 'punct-1',
                      'sourceOrder': 3,
                      'title': 'Bonus: Story?',
                      'chapterNumber': 2,
                    },
                    <String, Object?>{
                      'chapterId': 'punct-2',
                      'sourceOrder': 4,
                      'title': 'bonus/ story*',
                      'chapterNumber': 2,
                    },
                  ],
                }),
                200,
                headers: const <String, String>{
                  'content-type': 'application/json; charset=utf-8',
                },
              );
            case '/rpc/v1/sessions/pages':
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
              );
            default:
              return http.Response('unexpected', 404);
          }
        }),
      );
      addTearDown(runnerClient.close);

      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_cjk_dup',
          providerId: 'cjk-ext',
          externalId: 'cjk-series',
          title: 'Duplicate Label Series',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cjk_dup',
          'request': <String, Object?>{
            'providerId': 'cjk-ext',
            'externalId': 'cjk-series',
            'title': 'Duplicate Label Series',
            'requestedBy': 'tester',
          },
        },
      );

      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.requests.findById('req_cjk_dup')!.status,
        'completed',
        reason: 'jobError=${db.jobs.listRecent().first.lastError}',
      );
      final work = db.works.findByKey('cjk-ext', 'cjk-series')!;
      expect(work.chapterCount, 4);
      final cbzFiles = await libraryService.cbzPackager.resolveWorkCbzFiles(
        work,
      );
      expect(cbzFiles, hasLength(4));
      final names = cbzFiles.map((file) => path.basename(file.path)).toList();
      expect(names.toSet(), hasLength(4));
      for (final name in names) {
        expect(utf8.encode(name).length, lessThanOrEqualTo(160));
      }
      expect(names.any((name) => name.endsWith(' (2).cbz')), isTrue);
      expect(names.any((name) => name.endsWith(' (4).cbz')), isTrue);
    });

    test('imports multi-archive directories as naturally ordered volume CBZs by default and merges when isOneshot is true', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'multi_vol_data'));
      final releaseDir = Directory(
        path.join(dataDir.path, 'downloads', 'multi-vol-release'),
      );
      await releaseDir.create(recursive: true);

      // Write Vol 10 before Vol 2 to verify natural ordering regardless of FS order.
      final vol10 = File(path.join(releaseDir.path, 'Series Vol 10.zip'));
      final vol2 = File(path.join(releaseDir.path, 'Series Vol 2.zip'));
      final vol1 = File(path.join(releaseDir.path, 'Series Vol 1.zip'));
      await vol10.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('01.jpg', jpegBytes)),
        ),
      );
      await vol2.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('01.png', pngBytes))
            ..addFile(ArchiveFile.bytes('02.png', pngBytes)),
        ),
      );
      await vol1.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('01.jpg', jpegBytes)),
        ),
      );

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-multi-vol',
                    'name': 'Multi Volume Series',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': 'downloads/multi-vol-release',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_mv')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        sabnzbdClient: sabClient,
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_multi_vol',
          providerId: 'local',
          externalId: 'MV-1',
          title: 'Multi Volume Series',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_multi_vol',
          'downloadId': 'nzo-multi-vol',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'MV-1',
            'title': 'Multi Volume Series',
            'requestedBy': 'tester',
          },
        },
      );

      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_multi_vol')!.status, 'completed');
      final seriesWork = db.works.findByKey('local', 'MV-1')!;
      expect(seriesWork.relativePath, 'manga/Multi Volume Series -ID MV-1');
      expect(seriesWork.chapterCount, 3);
      expect(seriesWork.pageCount, 4);
      final seriesCbzs = await libraryService.cbzPackager.resolveWorkCbzFiles(
        seriesWork,
      );
      expect(
        seriesCbzs.map((file) => path.basename(file.path)).toList(),
        <String>['Series Vol 1.cbz', 'Series Vol 2.cbz', 'Series Vol 10.cbz'],
      );
      final inspected = <CbzInspectionSummary>[
        for (final file in seriesCbzs) await inspectCbzFile(file),
      ];
      expect(
        inspected.map((summary) => summary.comicInfo?.volume).toList(),
        <int?>[1, 2, 3],
      );

      // Same multi-archive directory with explicit isOneshot: true merges into one CBZ under doujinshi/.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_multi_oneshot',
          providerId: 'local',
          externalId: 'MV-ONESHOT',
          title: 'Merged Oneshot',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_multi_oneshot',
          'downloadId': 'nzo-multi-vol',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'MV-ONESHOT',
            'title': 'Merged Oneshot',
            'requestedBy': 'tester',
            'options': <String, Object?>{'isOneshot': true, 'isAdult': true},
          },
        },
      );

      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_multi_oneshot')!.status, 'completed');
      final oneshotWork = db.works.findByKey('local', 'MV-ONESHOT')!;
      expect(oneshotWork.relativePath, startsWith('doujinshi/'));
      expect(oneshotWork.chapterCount, 1);
      expect(oneshotWork.pageCount, 4);
      final oneshotCbzs = await libraryService.cbzPackager.resolveWorkCbzFiles(
        oneshotWork,
      );
      expect(oneshotCbzs, hasLength(1));
    });

    test('resolves requests independently across host match, search fallback, Prowlarr, cancellation, and actionable error', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'res_data'));
      final extDir = Directory(path.join(tempDir.path, 'res_ext'));
      await extDir.create(recursive: true);

      final bundleFile = File(path.join(extDir.path, 'dlsite.aix'));
      await bundleFile.writeAsBytes(const <int>[1, 2, 3]);
      final bundleSha = sha256.convert(const <int>[1, 2, 3]).toString();
      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-1',
        entry: DiscoveredExtensionInput(
          id: 'aidoku.dlsite-jp',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'DLsite Reader',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/dlsite.aix',
          sha256: bundleSha,
          languages: const <String>['ja'],
          contentRating: 'nsfw',
          allowedHosts: const <String>['dlsite.com'],
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'aidoku.dlsite-jp',
        artifactPath: bundleFile.path,
        sha256: bundleSha,
      );
      db.extensions.approveExtension('aidoku.dlsite-jp', bundleSha);

      final searchQueries = <String>[];
      final itemExternalIds = <String>[];
      var cancelOnSearch = false;
      var activeCancelId = '';
      var runnerSearchItems = <Map<String, Object?>>[];
      var prowlarrResults = <Map<String, Object?>>[];
      Map<String, Object?>? grabbedRelease;
      List<String>? prowlarrCategories;

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'tok',
        httpClient: MockClient((request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-1',
                'sha256': bundleSha,
                'sizeBytes': 3,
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
          if (request.url.path == '/rpc/v1/sessions/item') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final extId = body['externalId'] as String;
            itemExternalIds.add(extId);
            return http.Response(
              jsonEncode(<String, Object?>{
                'detail': <String, Object?>{
                  'providerId': 'aidoku.dlsite-jp',
                  'externalId': extId,
                  'title': 'Matched Manga',
                  'contentRating': 'safe',
                },
                'chapters': <Map<String, Object?>>[
                  <String, Object?>{'chapterId': 'ch-1', 'sourceOrder': 0},
                ],
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/pages') {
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
            );
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final prowlarrClient = ProwlarrClient(
        baseUrl: 'http://prowlarr.local:9696',
        apiKey: 'p-key',
        httpClient: MockClient((request) async {
          if (request.method == 'GET') {
            prowlarrCategories = request.url.queryParametersAll['categories'];
            return http.Response(jsonEncode(prowlarrResults), 200);
          }
          grabbedRelease = jsonDecode(request.body) as Map<String, Object?>;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(prowlarrClient.close);

      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        prowlarrClient: prowlarrClient,
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      void enqueueFulfill(String reqId, Map<String, Object?> req) {
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: reqId,
            providerId: req['providerId'] as String? ?? 'local',
            externalId: req['externalId'] as String,
            title: req['title'] as String,
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
          jobType: 'fulfill_request',
          maxAttempts: 1,
          nextRunAt: fixedTestUtcNow,
          payload: <String, Object?>{'remoteRequestId': reqId, 'request': req},
        );
      }

      // (a) sourceUrl host match (dlsite.com matches aidoku.dlsite-jp directly).
      enqueueFulfill('req_host_ok', <String, Object?>{
        'providerId': 'external-portal',
        'externalId': 'RJ01000010',
        'sourceUrl':
            'https://www.dlsite.com/maniax/work/=/product_id/RJ01000010.html',
        'title': 'Host Matched Manga',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_host_ok')!.status, 'completed');
      expect(searchQueries, isEmpty);
      expect(itemExternalIds.last, 'RJ01000010');

      // (b) notdlsite.com does NOT match aidoku.dlsite-jp; falls through to search
      // and Prowlarr fails cleanly with actionable TerminalJobError when unmatched.
      runnerSearchItems = <Map<String, Object?>>[
        <String, Object?>{
          'providerId': 'aidoku.dlsite-jp',
          'externalId': 'unrelated-1',
          'title': 'Completely Different Work',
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
        'title': 'Unique Unmatched Title',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      final negReq = db.requests.findById('req_host_neg')!;
      expect(negReq.status, 'failed');
      expect(
        negReq.error,
        contains(
          'No approved extension or configured Prowlarr indexer could fulfill '
          '"Unique Unmatched Title" (provider="external-portal").',
        ),
      );
      expect(searchQueries, contains('Unique Unmatched Title'));
      expect(grabbedRelease, isNull);

      // (c) Search-and-match fallback matches by work code/title and preserves
      // original request.externalId on the completed record.
      searchQueries.clear();
      runnerSearchItems = <Map<String, Object?>>[
        <String, Object?>{
          'providerId': 'aidoku.dlsite-jp',
          'externalId': 'dlsite-slug-777',
          'title': 'Fallback Title Match',
          'contentRating': 'safe',
        },
      ];
      enqueueFulfill('req_search_match', <String, Object?>{
        'providerId': 'anilist',
        'externalId': 'AL-777',
        'title': 'Fallback Title Match',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      final matchedReq = db.requests.findById('req_search_match')!;
      expect(matchedReq.status, 'completed');
      expect(matchedReq.libraryExternalId, 'AL-777');
      expect(itemExternalIds.last, 'dlsite-slug-777');

      // (d) Cancellation during search probe stops immediately without Prowlarr.
      cancelOnSearch = true;
      activeCancelId = 'req_cancel_probe';
      prowlarrCategories = null;
      enqueueFulfill('req_cancel_probe', <String, Object?>{
        'providerId': 'anilist',
        'externalId': 'AL-888',
        'title': 'Cancel Me',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_cancel_probe')!.status, 'cancelled');
      expect(prowlarrCategories, isNull);

      // (e) Prowlarr fallback grabs matching release on mangaIndexerCategories.
      cancelOnSearch = false;
      runnerSearchItems = const <Map<String, Object?>>[];
      prowlarrResults = <Map<String, Object?>>[
        <String, Object?>{
          'guid': 'g-manga-ok',
          'indexerId': 5,
          'title': '[Circle] Great Manga [RJ02000020]',
          'size': 2048,
          'protocol': 'usenet',
        },
      ];
      enqueueFulfill('req_prowlarr_fb', <String, Object?>{
        'providerId': 'anilist',
        'externalId': 'RJ02000020',
        'title': 'Great Manga',
        'requestedBy': 'tester',
      });
      expect(await worker.processNextAvailable(), isTrue);
      expect(prowlarrCategories, <String>['7000', '7030']);
      expect(grabbedRelease, <String, Object?>{
        'guid': 'g-manga-ok',
        'indexerId': 5,
      });
      expect(db.requests.findById('req_prowlarr_fb')!.status, 'downloading');
    });

    test('submits KeigoSub jobs strictly opt-in for oneshot CBZ and series dir, warns when unconfigured, and stays non-fatal on DomainError', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'ks_data'));
      final oneshotSrc = Directory(path.join(dataDir.path, 'oneshot_src'));
      final seriesSrc = Directory(path.join(dataDir.path, 'series_src'));
      await oneshotSrc.create(recursive: true);
      await seriesSrc.create(recursive: true);
      await File(path.join(oneshotSrc.path, '01.jpg')).writeAsBytes(jpegBytes);
      await File(path.join(seriesSrc.path, '01.jpg')).writeAsBytes(jpegBytes);

      final submittedBodies = <Map<String, Object?>>[];
      var failKeigoSub = false;
      final configuredKeigoSub = KeigoSubClient(
        baseUrl: 'http://keigosub.local:8080',
        apiKey: 'ks-key',
        httpClient: MockClient((request) async {
          if (failKeigoSub) {
            return http.Response('upstream down', 502);
          }
          submittedBodies.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('{"job_id":"ks-1","status":"queued"}', 202);
        }),
      );
      addTearDown(configuredKeigoSub.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final configuredWorker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ks_ext')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        keigoSubClient: configuredKeigoSub,
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      void enqueueImport(
        String reqId,
        String sourcePath, {
        required bool translate,
        required bool isOneshot,
      }) {
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: reqId,
            providerId: 'local',
            externalId: reqId,
            title: 'Title $reqId',
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
          jobType: 'import_directory',
          maxAttempts: 1,
          nextRunAt: fixedTestUtcNow,
          payload: <String, Object?>{
            'remoteRequestId': reqId,
            'sourcePath': sourcePath,
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': reqId,
              'title': 'Title $reqId',
              'translate': translate,
              'requestedBy': 'tester',
              'options': <String, Object?>{'isOneshot': isOneshot},
            },
          },
        );
      }

      // 1. translate: false skips KeigoSub completely.
      enqueueImport(
        'req_ks_skip',
        'oneshot_src',
        translate: false,
        isOneshot: true,
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      expect(submittedBodies, isEmpty);

      // 2. translate: true on oneshot sends CBZ file path and source: 'inkarr'.
      enqueueImport(
        'req_ks_one',
        'oneshot_src',
        translate: true,
        isOneshot: true,
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      expect(submittedBodies, hasLength(1));
      expect(submittedBodies.last['source'], 'inkarr');
      expect((submittedBodies.last['target_path'] as String), endsWith('.cbz'));

      // 3. translate: true on series sends series directory path (not .cbz file).
      enqueueImport(
        'req_ks_series',
        'series_src',
        translate: true,
        isOneshot: false,
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      expect(submittedBodies, hasLength(2));
      expect(submittedBodies.last['source'], 'inkarr');
      expect(
        (submittedBodies.last['target_path'] as String),
        isNot(endsWith('.cbz')),
      );

      // 4. DomainError from KeigoSub is non-fatal.
      failKeigoSub = true;
      enqueueImport(
        'req_ks_err',
        'oneshot_src',
        translate: true,
        isOneshot: true,
      );
      expect(await configuredWorker.processNextAvailable(), isTrue);
      final errReq = db.requests.findById('req_ks_err')!;
      expect(errReq.status, 'completed');
      expect(errReq.message, contains('KeigoSub submission skipped'));

      // 5. translate: true when unconfigured adds warning without failing import.
      final unconfiguredWorker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ks_ext2')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );
      enqueueImport(
        'req_ks_unconf',
        'oneshot_src',
        translate: true,
        isOneshot: true,
      );
      expect(await unconfiguredWorker.processNextAvailable(), isTrue);
      final unconfReq = db.requests.findById('req_ks_unconf')!;
      expect(unconfReq.status, 'completed');
      expect(
        unconfReq.message,
        contains('Translation requested, but KeigoSub is not configured.'),
      );
    });

    test('handles translateOnly for library hits, unconfigured/failing KeigoSub, active-job attach, and missing works', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'tr_only_data'));
      final seriesSrc = Directory(path.join(dataDir.path, 'tr_series_src'));
      await seriesSrc.create(recursive: true);
      await File(path.join(seriesSrc.path, '01.jpg')).writeAsBytes(jpegBytes);

      final doujinDir = Directory(path.join(dataDir.path, 'doujinshi'));
      await doujinDir.create(recursive: true);
      final doujinFile = File(path.join(doujinDir.path, 'sample.cbz'));
      await doujinFile.writeAsBytes(const <int>[1, 2, 3]);
      final mangaSeriesDir = Directory(
        path.join(dataDir.path, 'media', 'manga', 'Series One'),
      );
      await mangaSeriesDir.create(recursive: true);

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.works
        ..upsert(
          MangaWorkRecord(
            externalId: 'RJ11112222',
            providerId: 'ext-one',
            canonicalIds: const <String, String>{'ext-one': 'RJ11112222'},
            title: 'Existing Doujin',
            authors: const <String>['Author A'],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'doujinshi/sample.cbz',
            pageCount: 10,
            chapterCount: 1,
            updatedAt: now,
          ),
        )
        ..upsert(
          MangaWorkRecord(
            externalId: 'SERIES-1',
            providerId: 'ext-one',
            canonicalIds: const <String, String>{'ext-one': 'SERIES-1'},
            title: 'Existing Series',
            authors: const <String>['Author B'],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'manga/Series One',
            pageCount: 20,
            chapterCount: 2,
            updatedAt: now,
          ),
        );

      const secretApiKey = 'ks-secret-token-xyz';
      final submittedBodies = <Map<String, Object?>>[];
      var failKeigoSub = false;
      final webhookEvents = <Map<String, Object?>>[];
      final keigoSubClient = KeigoSubClient(
        baseUrl: 'http://keigosub.local:8080',
        apiKey: secretApiKey,
        httpClient: MockClient((request) async {
          if (failKeigoSub) {
            return http.Response('upstream error $secretApiKey', 502);
          }
          submittedBodies.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('{"job_id":"ks-tr-1","status":"queued"}', 202);
        }),
      );
      addTearDown(keigoSubClient.close);

      final redactor = SecretRedactor()..register(secretApiKey);
      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: 'http://webhook.local/hook',
        webhookSecret: 'hook-secret',
        instanceId: 'inkarr',
        redactor: redactor,
        httpClient: MockClient((request) async {
          webhookEvents.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('ok', 200);
        }),
        clock: () => fixedTestUtcNow,
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'tr_ext')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: webhookDispatcher,
        keigoSubClient: keigoSubClient,
        anilistEnabled: false,
        redactor: redactor,
        clock: () => fixedTestUtcNow,
      );

      void enqueueTranslateOnly(
        String reqId, {
        required String providerId,
        required String externalId,
        required String title,
        Map<String, Object?> extraOptions = const <String, Object?>{},
        DateTime? timestamp,
      }) {
        final ts = formatSqliteUtcTimestamp(timestamp ?? fixedTestUtcNow);
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: reqId,
            providerId: providerId,
            externalId: externalId,
            title: title,
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: ts,
            updatedAt: ts,
          ),
        );
        db.jobs.enqueue(
          jobType: 'fulfill_request',
          maxAttempts: 3,
          nextRunAt: fixedTestUtcNow,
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

      // 1. Library hit via work code on doujinshi .cbz submits directly without download.
      enqueueTranslateOnly(
        'req_tr_doujin',
        providerId: 'other-provider',
        externalId: 'alias-RJ11112222',
        title: 'Existing Doujin',
      );
      expect(await worker.processNextAvailable(), isTrue);
      final doujinReq = db.requests.findById('req_tr_doujin')!;
      expect(doujinReq.status, 'completed');
      expect(doujinReq.progressPercent, 100);
      expect(doujinReq.stage, 'translated');
      expect(doujinReq.libraryExternalId, 'RJ11112222');
      expect(submittedBodies, hasLength(1));
      expect(submittedBodies.last['source'], 'inkarr');
      expect(submittedBodies.last['target_path'], doujinFile.path);
      expect(submittedBodies.last['group_name'], 'Author A');
      expect(webhookEvents.last['stage'], 'translated');

      // 2. Library hit on manga/ series submits series directory path.
      enqueueTranslateOnly(
        'req_tr_series',
        providerId: 'ext-one',
        externalId: 'SERIES-1',
        title: 'Existing Series',
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_tr_series')!.stage, 'translated');
      expect(submittedBodies, hasLength(2));
      expect(submittedBodies.last['target_path'], mangaSeriesDir.path);

      // 3. KeigoSub HTTP failure fails loudly with redacted message.
      failKeigoSub = true;
      enqueueTranslateOnly(
        'req_tr_fail_ks',
        providerId: 'ext-one',
        externalId: 'SERIES-1',
        title: 'Existing Series',
      );
      expect(await worker.processNextAvailable(), isTrue);
      final failKsReq = db.requests.findById('req_tr_fail_ks')!;
      expect(failKsReq.status, 'failed');
      expect(failKsReq.error, isNotNull);
      expect(failKsReq.error, isNot(contains(secretApiKey)));
      failKeigoSub = false;

      // 4. Unconfigured KeigoSub fails loudly on library hit.
      final unconfiguredWorker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'tr_ext2')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: webhookDispatcher,
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );
      enqueueTranslateOnly(
        'req_tr_unconf',
        providerId: 'ext-one',
        externalId: 'SERIES-1',
        title: 'Existing Series',
      );
      expect(await unconfiguredWorker.processNextAvailable(), isTrue);
      final unconfReq = db.requests.findById('req_tr_unconf')!;
      expect(unconfReq.status, 'failed');
      expect(
        unconfReq.error,
        contains('Translation requested, but KeigoSub is not configured.'),
      );

      // 5. Active-job attach via findActiveByMedia sets translate_requested=1
      //    and triggers KeigoSub on promotion even when active job had translate: false.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_dl_active',
          providerId: 'ext-one',
          externalId: 'NEW-WORK-1',
          title: 'New Work 1',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 40,
          stage: 'downloading',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      enqueueTranslateOnly(
        'req_tr_attach_media',
        providerId: 'ext-one',
        externalId: 'NEW-WORK-1',
        title: 'New Work 1',
        timestamp: fixedTestUtcNow.add(const Duration(seconds: 5)),
      );
      expect(await worker.processNextAvailable(), isTrue);
      final attachReq = db.requests.findById('req_tr_attach_media')!;
      expect(attachReq.status, 'completed');
      expect(attachReq.stage, 'attached');
      expect(attachReq.message, contains('req_dl_active'));
      expect(db.requests.isTranslateRequested('req_dl_active'), isTrue);

      db.jobs.enqueue(
        jobType: 'import_directory',
        maxAttempts: 1,
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_dl_active',
          'sourcePath': 'tr_series_src',
          'request': <String, Object?>{
            'providerId': 'ext-one',
            'externalId': 'NEW-WORK-1',
            'title': 'New Work 1',
            'translate': false,
            'requestedBy': 'tester',
            'options': <String, Object?>{'isOneshot': false},
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_dl_active')!.status, 'completed');
      expect(submittedBodies, hasLength(3));
      expect(submittedBodies.last['external_id'], 'NEW-WORK-1');

      // 6. Active-job attach via explicit targetRemoteRequestId.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_dl_target',
          providerId: 'ext-one',
          externalId: 'TARGET-2',
          title: 'Target 2',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      enqueueTranslateOnly(
        'req_tr_attach_target',
        providerId: 'different-provider',
        externalId: 'DIFFERENT-ID',
        title: 'Target 2',
        extraOptions: const <String, Object?>{
          'targetRemoteRequestId': 'req_dl_target',
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_tr_attach_target')!.stage, 'attached');
      expect(db.requests.isTranslateRequested('req_dl_target'), isTrue);

      // 7. Missing work and no active job fails loudly.
      enqueueTranslateOnly(
        'req_tr_missing',
        providerId: 'ext-one',
        externalId: 'NO-SUCH-WORK',
        title: 'Missing Work',
      );
      expect(await worker.processNextAvailable(), isTrue);
      final missingReq = db.requests.findById('req_tr_missing')!;
      expect(missingReq.status, 'failed');
      expect(
        missingReq.error,
        contains('not in the library or active queue yet'),
      );
    });

    test('does not match sourceUrl against downloadUrl, id, or name without declared allowedHosts', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'no_host_data'));
      final extDir = Directory(path.join(tempDir.path, 'no_host_ext'));
      await extDir.create(recursive: true);

      final bundleFile = File(path.join(extDir.path, 'dlsite.aix'));
      await bundleFile.writeAsBytes(const <int>[1, 2, 3]);
      final bundleSha = sha256.convert(const <int>[1, 2, 3]).toString();
      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-1',
        entry: DiscoveredExtensionInput(
          id: 'aidoku.dlsite-jp',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'DLsite Reader',
          version: '1.0.0',
          downloadUrl: 'https://dlsite.com/ext/dlsite.aix',
          sha256: bundleSha,
          languages: const <String>['ja'],
          contentRating: 'nsfw',
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'aidoku.dlsite-jp',
        artifactPath: bundleFile.path,
        sha256: bundleSha,
      );
      db.extensions.approveExtension('aidoku.dlsite-jp', bundleSha);

      var searchCalls = 0;
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'tok',
        httpClient: MockClient((request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-no-host',
                'sha256': bundleSha,
                'sizeBytes': 3,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/search') {
            searchCalls += 1;
            return http.Response('{"items":[],"hasMore":false}', 200);
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_no_declared_host',
          providerId: 'external-portal',
          externalId: 'EXT-101',
          title: 'Unmatched Host Title',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 1,
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_no_declared_host',
          'request': <String, Object?>{
            'providerId': 'external-portal',
            'externalId': 'EXT-101',
            'sourceUrl': 'https://www.dlsite.com/maniax/work/101',
            'title': 'Unmatched Host Title',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(searchCalls, greaterThan(0));
      expect(db.requests.findById('req_no_declared_host')!.status, 'failed');
    });

    test('rejects single-label and invalid allowedHosts during RunnerCatalogEntry parsing and host matching', () async {
      for (final invalidHosts in <Object?>[
        const <String>['com'],
        const <String>['*.com'],
        const <String>['localhost'],
        const <String>['10.0.0.1'],
        const <String>['.example.com'],
        const <Object?>['dlsite.com', 42],
        'dlsite.com',
      ]) {
        expect(
          () => RunnerCatalogEntry.fromJson(<String, Object?>{
            'id': 'bad-host-ext',
            'name': 'Bad Host Ext',
            'version': '1.0.0',
            'downloadUrl': 'https://repo.example.com/bad.aix',
            'allowedHosts': invalidHosts,
          }, defaultEcosystem: ExtensionEcosystem.aidoku),
          throwsA(isA<FormatException>()),
          reason: 'Expected allowedHosts=$invalidHosts to throw',
        );
      }

      // Legacy DB row with overly broad/invalid allowedHosts must never match via JobWorker.
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'bad_host_data'));
      final extDir = Directory(path.join(tempDir.path, 'bad_host_ext'));
      await extDir.create(recursive: true);

      final bundleFile = File(path.join(extDir.path, 'broad.aix'));
      await bundleFile.writeAsBytes(const <int>[1, 2, 3]);
      final bundleSha = sha256.convert(const <int>[1, 2, 3]).toString();
      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.manager.database.execute(
        'INSERT INTO installed_extensions ('
        '  id, repo_id, ecosystem, name, version, download_url, sha256, '
        '  approved_sha256, status, languages_json, content_rating, '
        '  api_family, allowed_hosts_json, settings_json, artifact_path, '
        '  updated_at'
        ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?);',
        <Object?>[
          'aidoku.broad',
          'repo-1',
          'aidoku',
          'Broad Ext',
          '1.0.0',
          'https://repo.example.com/broad.aix',
          bundleSha,
          bundleSha,
          'approved',
          '["ja"]',
          'safe',
          jsonEncode(const <String>[
            'com',
            '*.com',
            'localhost',
            '.example.com',
          ]),
          '{}',
          bundleFile.path,
          now,
        ],
      );

      var getItemCalls = 0;
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'tok',
        httpClient: MockClient((request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-broad',
                'sha256': bundleSha,
                'sizeBytes': 3,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/item') {
            getItemCalls += 1;
            return http.Response('{}', 404);
          }
          if (request.url.path == '/rpc/v1/sessions/search') {
            return http.Response('{"items":[],"hasMore":false}', 200);
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );

      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_broad_host',
          providerId: 'external-portal',
          externalId: 'EXT-202',
          title: 'Unmatched Broad Host Title',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 1,
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_broad_host',
          'request': <String, Object?>{
            'providerId': 'external-portal',
            'externalId': 'EXT-202',
            'sourceUrl': 'https://www.dlsite.com/maniax/work/202',
            'title': 'Unmatched Broad Host Title',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(getItemCalls, 0);
      expect(db.requests.findById('req_broad_host')!.status, 'failed');
    });

    test('createRequest + processNextAvailable runs immediately with fixed past clock', () async {
      final pastClock = DateTime.utc(2020, 1, 2, 3, 4, 5);
      final db = InkarrDatabase.inMemory(clock: () => pastClock);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'past_clock_data'));
      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final extensionService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(
          path.join(tempDir.path, 'past_clock_ext'),
        ),
        runnerClient: runnerClient,
        clock: () => pastClock,
      );
      addTearDown(extensionService.close);
      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'inkarr',
        clock: () => pastClock,
      );
      final fulfillmentService = FulfillmentService(
        database: db,
        extensionService: extensionService,
        runnerClient: runnerClient,
        aniListClient: AniListClient(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        coverCacheService: CoverCacheService(
          coversDirectory: Directory(path.join(tempDir.path, 'past_covers')),
          fetchRunnerMedia: (_) async => throw UnimplementedError(),
        ),
        prowlarrClient: null,
        libraryService: libraryService,
        metadataHydrator: MetadataHydrator(
          database: db,
          cbzPackager: libraryService.cbzPackager,
          aniListClient: AniListClient(
            httpClient: MockClient((_) async => http.Response('{}', 200)),
          ),
          extensionService: extensionService,
          runnerClient: runnerClient,
          komgaNotifier: libraryService.komgaNotifier,
          clock: () => pastClock,
        ),
        webhookDispatcher: webhookDispatcher,
        anilistEnabled: false,
        clock: () => pastClock,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extensionService,
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: webhookDispatcher,
        anilistEnabled: false,
        clock: () => pastClock,
      );

      final created = await fulfillmentService.createRequest(
        const FulfillmentRequestPayload(
          providerId: 'local',
          externalId: 'PAST-1',
          title: 'Past Clock Work',
          requestedBy: 'tester',
        ),
      );
      expect(await worker.processNextAvailable(now: pastClock), isTrue);
      expect(db.requests.findById(created.remoteRequestId)!.status, 'failed');
    });

    test('step 3 never collides on raw numeric externalId and retries transient runner errors', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'step3_data'));
      final extDir = Directory(path.join(tempDir.path, 'step3_ext'));
      await extDir.create(recursive: true);

      final bundleFile = File(path.join(extDir.path, 'ext.aix'));
      await bundleFile.writeAsBytes(const <int>[4, 5, 6]);
      final bundleSha = sha256.convert(const <int>[4, 5, 6]).toString();
      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-1',
        entry: DiscoveredExtensionInput(
          id: 'ext-one',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Ext One',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/ext.aix',
          sha256: bundleSha,
          languages: const <String>['en'],
          contentRating: 'safe',
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'ext-one',
        artifactPath: bundleFile.path,
        sha256: bundleSha,
      );
      db.extensions.approveExtension('ext-one', bundleSha);

      var failSearch = false;
      var itemCalls = 0;
      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'tok',
        httpClient: MockClient((request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-step3',
                'sha256': bundleSha,
                'sizeBytes': 3,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/search') {
            if (failSearch) {
              return http.Response('bad gateway', 502);
            }
            return http.Response(
              jsonEncode(const <String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'providerId': 'ext-one',
                    'externalId': '42',
                    'title': 'Completely Different Manga',
                    'contentRating': 'safe',
                  },
                ],
                'hasMore': false,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/item') {
            itemCalls += 1;
            return http.Response('unexpected item call', 404);
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: extDir,
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );

      final now = formatSqliteUtcTimestamp(fixedTestUtcNow);
      // 1. Collision guard on raw numeric externalId "42".
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_id_collision',
          providerId: 'other-provider',
          externalId: '42',
          title: 'Requested Manga Title',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 1,
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_id_collision',
          'request': <String, Object?>{
            'providerId': 'other-provider',
            'externalId': '42',
            'title': 'Requested Manga Title',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(itemCalls, 0);
      expect(db.requests.findById('req_id_collision')!.status, 'failed');

      // 2. Transient search error reschedules with backoff instead of failing terminally.
      failSearch = true;
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_transient_search',
          providerId: 'other-provider',
          externalId: 'EXT-77',
          title: 'Transient Search Manga',
          requestedBy: 'tester',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final retryJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 3,
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_transient_search',
          'request': <String, Object?>{
            'providerId': 'other-provider',
            'externalId': 'EXT-77',
            'title': 'Transient Search Manga',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final afterRetry = db.jobs.listRecent().firstWhere(
        (job) => job.id == retryJob.id,
      );
      expect(afterRetry.status, 'pending');
      expect(afterRetry.attempts, 1);
      expect(db.requests.findById('req_transient_search')!.status, 'queued');
    });

    test('ratchets isAdult to true on status and webhook when extension detail reports adult rating', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'adult_ratchet_data'));
      final extDir = Directory(path.join(tempDir.path, 'adult_ratchet_ext'));
      await extDir.create(recursive: true);

      final bundleFile = File(path.join(extDir.path, 'adult.aix'));
      await bundleFile.writeAsBytes(const <int>[1, 2, 3]);
      final bundleSha = sha256.convert(const <int>[1, 2, 3]).toString();
      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-1',
        entry: DiscoveredExtensionInput(
          id: 'ext-adult',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Adult Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/adult.aix',
          sha256: bundleSha,
          languages: const <String>['ja'],
          contentRating: 'nsfw',
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'ext-adult',
        artifactPath: bundleFile.path,
        sha256: bundleSha,
      );
      db.extensions.approveExtension('ext-adult', bundleSha);

      final webhookEvents = <Map<String, Object?>>[];
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: 'https://portal.example.com/hook',
        webhookSecret: 'secret',
        instanceId: 'inkarr',
        clock: () => fixedTestUtcNow,
        httpClient: MockClient((request) async {
          webhookEvents.add(jsonDecode(request.body) as Map<String, Object?>);
          return http.Response('{}', 200);
        }),
      );
      addTearDown(webhookDispatcher.close);

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'tok',
        httpClient: MockClient((request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-adult',
                'sha256': bundleSha,
                'sizeBytes': 3,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/item') {
            return http.Response(
              jsonEncode(const <String, Object?>{
                'detail': <String, Object?>{
                  'providerId': 'ext-adult',
                  'externalId': 'AD-1',
                  'title': 'Adult Discovery',
                  'contentRating': 'nsfw',
                },
                'chapters': <Map<String, Object?>>[
                  <String, Object?>{'chapterId': 'ch-1', 'sourceOrder': 0},
                ],
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/pages') {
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
            );
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final extensionService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: runnerClient,
        clock: () => fixedTestUtcNow,
      );
      addTearDown(extensionService.close);
      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );
      final fulfillmentService = FulfillmentService(
        database: db,
        extensionService: extensionService,
        runnerClient: runnerClient,
        aniListClient: AniListClient(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        coverCacheService: CoverCacheService(
          coversDirectory: Directory(path.join(tempDir.path, 'adult_covers')),
          fetchRunnerMedia: (_) async => throw UnimplementedError(),
        ),
        prowlarrClient: null,
        libraryService: libraryService,
        metadataHydrator: MetadataHydrator(
          database: db,
          cbzPackager: libraryService.cbzPackager,
          aniListClient: AniListClient(
            httpClient: MockClient((_) async => http.Response('{}', 200)),
          ),
          extensionService: extensionService,
          runnerClient: runnerClient,
          komgaNotifier: libraryService.komgaNotifier,
          clock: () => fixedTestUtcNow,
        ),
        webhookDispatcher: webhookDispatcher,
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extensionService,
        runnerClient: runnerClient,
        libraryService: libraryService,
        webhookDispatcher: webhookDispatcher,
        anilistEnabled: false,
        clock: () => fixedTestUtcNow,
      );

      final created = await fulfillmentService.createRequest(
        const FulfillmentRequestPayload(
          providerId: 'ext-adult',
          externalId: 'AD-1',
          title: 'Initially Safe Request',
          isAdult: false,
          requestedBy: 'tester',
        ),
      );
      expect(created.isAdult, isFalse);

      expect(await worker.processNextAvailable(now: fixedTestUtcNow), isTrue);
      final statuses = fulfillmentService.getRequestsStatus(<String>[
        created.remoteRequestId,
      ]);
      expect(statuses.single.status, 'completed');
      expect(statuses.single.isAdult, isTrue);
      expect(statuses.single.toJson()['isAdult'], isTrue);
      expect(webhookEvents.last['isAdult'], isTrue);

      // Ratchet prevents downgrading true -> false.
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

    test('marks job terminal when request is missing or already failed and awaits startup recovery webhooks in stop()', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'slice2_worker_data'));
      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final webhookStarted = Completer<void>();
      final webhookRelease = Completer<void>();
      var webhookFinished = false;
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: 'http://uniseerr.local:3000/api/v1/webhooks/fulfillment',
        webhookSecret: 'hook-secret',
        instanceId: 'inkarr',
        clock: () => fixedTestUtcNow,
        httpClient: MockClient((_) async {
          if (!webhookStarted.isCompleted) {
            webhookStarted.complete();
          }
          await webhookRelease.future;
          webhookFinished = true;
          return http.Response('{}', 200);
        }),
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'slice2_ext')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: webhookDispatcher,
        clock: () => fixedTestUtcNow,
      );

      // 1. Missing request -> job marked cancelled (never stuck running).
      final orphanJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_missing',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'MISS-1',
            'title': 'Missing Req',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(now: fixedTestUtcNow), isTrue);
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == orphanJob.id).status,
        'cancelled',
      );

      // 2. Already-failed request -> job marked failed (never stuck running).
      final nowStr = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_already_failed',
          providerId: 'local',
          externalId: 'FAIL-1',
          title: 'Failed Req',
          requestedBy: 'tester',
          status: 'failed',
          progressPercent: 10,
          stage: 'failed',
          error: 'prior failure',
          isAdult: false,
          createdAt: nowStr,
          updatedAt: nowStr,
        ),
      );
      final failedJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_already_failed',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'FAIL-1',
            'title': 'Failed Req',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(now: fixedTestUtcNow), isTrue);
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == failedJob.id).status,
        'failed',
      );

      // 3. Startup recovery webhook is awaited by stop().
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_recover',
          providerId: 'local',
          externalId: 'REC-1',
          title: 'Recover Req',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: nowStr,
          updatedAt: nowStr,
        ),
      );
      final recoverJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        nextRunAt: fixedTestUtcNow,
        maxAttempts: 1,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_recover',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'REC-1',
            'title': 'Recover Req',
            'requestedBy': 'tester',
          },
        },
      );
      expect(db.jobs.claimNextDue(now: fixedTestUtcNow)?.id, recoverJob.id);

      worker.start();
      await webhookStarted.future;
      final stopFuture = worker.stop();
      expect(webhookFinished, isFalse);
      webhookRelease.complete();
      await stopFuture;
      expect(webhookFinished, isTrue);
    });

    test('DownloadImportRunner rejects symlinks inside completed download directory', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'sym_inner_data'));
      final releaseDir = Directory(
        path.join(dataDir.path, 'downloads', 'sym-release'),
      );
      await releaseDir.create(recursive: true);
      final targetFile = File(path.join(tempDir.path, 'outside.jpg'));
      await targetFile.writeAsBytes(jpegBytes);
      try {
        await Link(path.join(releaseDir.path, '01.jpg'))
            .create(targetFile.path);
      } on FileSystemException {
        return;
      }

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sabnzbd.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(const <String, Object?>{
              'history': <String, Object?>{
                'slots': <Map<String, Object?>>[
                  <String, Object?>{
                    'nzo_id': 'nzo-inner-sym',
                    'name': 'Inner Symlink',
                    'category': 'manga',
                    'status': 'Completed',
                    'storage': 'downloads/sym-release',
                  },
                ],
              },
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(sabClient.close);

      final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'sym_ext')),
          runnerClient: runnerClient,
          clock: () => fixedTestUtcNow,
        ),
        runnerClient: runnerClient,
        libraryService: buildTestLibraryService(
          database: db,
          dataDirectory: dataDir,
        ),
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
          clock: () => fixedTestUtcNow,
        ),
        sabnzbdClient: sabClient,
        clock: () => fixedTestUtcNow,
      );

      final nowStr = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_inner_sym',
          providerId: 'local',
          externalId: 'SYM-INNER',
          title: 'Inner Symlink',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          isAdult: false,
          createdAt: nowStr,
          updatedAt: nowStr,
        ),
      );
      final job = db.jobs.enqueue(
        jobType: 'poll_download',
        nextRunAt: fixedTestUtcNow,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_inner_sym',
          'downloadId': 'nzo-inner-sym',
          'request': <String, Object?>{
            'providerId': 'local',
            'externalId': 'SYM-INNER',
            'title': 'Inner Symlink',
            'requestedBy': 'tester',
          },
        },
      );

      expect(await worker.processNextAvailable(now: fixedTestUtcNow), isTrue);
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == job.id).status,
        'failed',
      );
      expect(db.requests.findById('req_inner_sym')!.error, contains('symlink'));
    });

    test('InkarrApp.close closes its owned ProviderPool and leaves an injected pool open (P3-B1)', () async {
      final ownedConfig = InkarrConfig(
        configDir: path.join(tempDir.path, 'pool_owned_cfg'),
        dataDir: path.join(tempDir.path, 'pool_owned_data'),
        mangaDir: path.join(tempDir.path, 'pool_owned_data', 'media', 'manga'),
        doujinshiDir: path.join(tempDir.path, 'pool_owned_data', 'doujinshi'),
        apiKey: 'inkarr-pool-key',
      );
      final ownedDb = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      final ownedApp = InkarrApp.create(
        config: ownedConfig,
        database: ownedDb,
        clock: () => fixedTestUtcNow,
      );
      expect(ownedApp.providerPool, isNotNull);
      expect(ownedApp.providerPool!.isClosed, isFalse);
      expect(ownedApp.ownsProviderPool, isTrue);
      await ownedApp.close();
      expect(ownedApp.providerPool!.isClosed, isTrue);

      final injectedPool = ProviderPool(workers: 1);
      addTearDown(injectedPool.close);
      final injectedConfig = InkarrConfig(
        configDir: path.join(tempDir.path, 'pool_inj_cfg'),
        dataDir: path.join(tempDir.path, 'pool_inj_data'),
        mangaDir: path.join(tempDir.path, 'pool_inj_data', 'media', 'manga'),
        doujinshiDir: path.join(tempDir.path, 'pool_inj_data', 'doujinshi'),
        apiKey: 'inkarr-pool-key',
      );
      final injectedDb = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      final injectedApp = InkarrApp.create(
        config: injectedConfig,
        database: injectedDb,
        providerPool: injectedPool,
        clock: () => fixedTestUtcNow,
      );
      expect(identical(injectedApp.providerPool, injectedPool), isTrue);
      expect(injectedApp.ownsProviderPool, isFalse);
      await injectedApp.close();
      expect(injectedPool.isClosed, isFalse);
    });
  });
}
