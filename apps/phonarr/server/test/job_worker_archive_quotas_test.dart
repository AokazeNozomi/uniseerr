import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:test/test.dart';

import 'job_worker_fixture.dart';
import 'test_support.dart';

final class _CancellingArchiveExtractor extends ArchiveExtractor {
  _CancellingArchiveExtractor({required this.onExtract});

  final Future<void> Function() onExtract;

  @override
  Future<void> extract(
    File archiveFile,
    Directory targetDirectory, {
    ArchiveQuotas quotas = const ArchiveQuotas(),
  }) => onExtract();
}

void main() {
  final dueAt = DateTime.utc(2020, 1, 1);
  late Directory tempDir;

  setUp(() async {
    tempDir = await createPackageTestTempDir('phonarr_archive_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('JobWorker archive extraction, quotas, and symlink blocking', () {
    test('extracts completed qBittorrent single-file zip and zip directory without modifying seeding files', () async {
      final harness = JobWorkerHarness.create(tempDir: tempDir, name: 'zip');
      final qbDir = Directory(path.join(harness.dataDirectory.path, 'qb'));
      final zippedFolder = Directory(path.join(qbDir.path, 'dir_release'));
      await zippedFolder.create(recursive: true);

      final singleZipBytes = ZipEncoder().encode(
        Archive()
          ..addFile(ArchiveFile.bytes('01_single.mp3', <int>[1, 2, 3, 4])),
      );
      final singleZipFile = File(path.join(qbDir.path, 'single_release.zip'));
      await singleZipFile.writeAsBytes(singleZipBytes);

      final dirZipBytes = ZipEncoder().encode(
        Archive()
          ..addFile(ArchiveFile.bytes('01_nested.mp3', <int>[5, 6, 7, 8])),
      );
      final dirZipFile = File(path.join(zippedFolder.path, 'part1.zip'));
      await dirZipFile.writeAsBytes(dirZipBytes);

      var torrentList = <Map<String, Object?>>[
        <String, Object?>{
          'hash': 'hash-single-zip',
          'name': '[RJ900001] Single Zip',
          'state': 'uploading',
          'category': 'asmr',
          'progress': 1.0,
          'content_path': 'qb/single_release.zip',
          'save_path': 'qb',
        },
        <String, Object?>{
          'hash': 'hash-dir-zip',
          'name': '[RJ900002] Dir Zip',
          'state': 'uploading',
          'category': 'asmr',
          'progress': 1.0,
          'content_path': 'qb/dir_release',
          'save_path': 'qb',
        },
        <String, Object?>{
          'hash': 'hash-missing',
          'name': '[RJ900003] Missing Path',
          'state': 'uploading',
          'category': 'asmr',
          'progress': 1.0,
          'content_path': 'qb/does_not_exist.zip',
          'save_path': 'qb',
        },
      ];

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
          return http.Response(jsonEncode(torrentList), 200);
        }),
      );
      addTearDown(qbClient.close);

      final worker = harness.buildWorker(qbittorrentClient: qbClient);
      for (final entry in const <(String, String, String, String)>[
        ('req_single_zip', 'RJ900001', 'Single Zip', 'hash-single-zip'),
        ('req_dir_zip', 'RJ900002', 'Dir Zip', 'hash-dir-zip'),
        ('req_missing_zip', 'RJ900003', 'Missing Path', 'hash-missing'),
      ]) {
        harness.insertRequest(
          remoteRequestId: entry.$1,
          externalId: entry.$2,
          title: entry.$3,
          status: 'downloading',
          progressPercent: 50,
          downloadId: entry.$4,
        );
        harness.database.jobs.enqueue(
          jobType: 'poll_download',
          payload: <String, Object?>{
            'remoteRequestId': entry.$1,
            'downloadId': entry.$4,
            'request': <String, Object?>{
              'externalId': entry.$2,
              'title': entry.$3,
              'requestedBy': 'tester',
            },
            'pollCount': 0,
          },
          nextRunAt: dueAt,
        );
      }

      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);

      expect(
        harness.database.requests.findById('req_single_zip')!.status,
        'completed',
      );
      expect(
        harness.database.requests.findById('req_dir_zip')!.status,
        'completed',
      );
      expect(
        harness.database.requests.findById('req_missing_zip')!.status,
        'failed',
      );
      expect(
        harness.database.works.findByExternalId('RJ900001')!.trackCount,
        1,
      );
      expect(
        harness.database.works.findByExternalId('RJ900002')!.trackCount,
        1,
      );

      expect(await singleZipFile.exists(), isTrue);
      expect(await singleZipFile.readAsBytes(), singleZipBytes);
      expect(await dirZipFile.exists(), isTrue);
      expect(await dirZipFile.readAsBytes(), dirZipBytes);
      expect(
        await Directory(
          path.join(
            harness.dataDirectory.path,
            '.downloads',
            'req_single_zip-extract',
          ),
        ).exists(),
        isFalse,
      );
      expect(
        await Directory(
          path.join(
            harness.dataDirectory.path,
            '.downloads',
            'req_dir_zip-extract',
          ),
        ).exists(),
        isFalse,
      );

      final linkPath = path.join(qbDir.path, 'symlink_release.zip');
      var linkCreated = false;
      try {
        await Link(linkPath).create(singleZipFile.path);
        linkCreated = true;
      } on FileSystemException {
        // Windows without Developer Mode/elevation may disallow symlinks.
      }
      if (linkCreated) {
        torrentList = <Map<String, Object?>>[
          <String, Object?>{
            'hash': 'hash-symlink',
            'name': '[RJ900004] Symlink Zip',
            'state': 'uploading',
            'category': 'asmr',
            'progress': 1.0,
            'content_path': 'qb/symlink_release.zip',
            'save_path': 'qb',
          },
        ];
        harness.insertRequest(
          remoteRequestId: 'req_symlink',
          externalId: 'RJ900004',
          title: 'Symlink Zip',
          status: 'downloading',
          progressPercent: 50,
          downloadId: 'hash-symlink',
        );
        harness.database.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_symlink',
            'downloadId': 'hash-symlink',
            'request': <String, Object?>{
              'externalId': 'RJ900004',
              'title': 'Symlink Zip',
              'requestedBy': 'tester',
            },
            'pollCount': 0,
          },
          nextRunAt: dueAt,
        );
        expect(await worker.processNextAvailable(), isTrue);
        final symlinkReq = harness.database.requests.findById('req_symlink')!;
        expect(symlinkReq.status, 'failed');
        expect(symlinkReq.error, contains('symlink'));
      }
    });

    test('preserves colliding filenames across multi-disc archives in both import and download paths', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final disc1Bytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('01.flac', <int>[1, 2, 3, 4])),
      );
      final disc2Bytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('01.flac', <int>[5, 6, 7, 8])),
      );

      final extDir = Directory(path.join(tempDir.path, 'multidisc_ext'));
      await extDir.create(recursive: true);
      final extFile = File(path.join(extDir.path, 'ext.px'));
      final pxBytes = <int>[1, 2, 3];
      await extFile.writeAsBytes(pxBytes);
      final sha = sha256.convert(pxBytes).toString();
      db.extensions.upsertDiscoveredExtension(
        id: 'ext-multidisc',
        repoId: 'repo-1',
        name: 'MultiDisc Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/ext.px',
        sha256: sha,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['download'],
      );
      db.extensions.setArtifactPath('ext-multidisc', extFile.path);
      db.extensions.approveExtension('ext-multidisc', sha);

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'multidisc',
        database: db,
        runnerHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-multi',
                'sha256': sha,
                'sizeBytes': pxBytes.length,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/download_plan') {
            return http.Response(
              jsonEncode(const <String, Object?>{
                'kind': 'archive',
                'volumes': <Map<String, Object?>>[
                  <String, Object?>{
                    'filename': 'Disc1.zip',
                    'url': 'https://audio.example.com/Disc1.zip',
                  },
                  <String, Object?>{
                    'filename': 'Disc2.zip',
                    'url': 'https://audio.example.com/Disc2.zip',
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/media/stream') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final url = body['url'] as String;
            final bytes = url.endsWith('Disc1.zip') ? disc1Bytes : disc2Bytes;
            return http.Response.bytes(
              <int>[
                ...encodeMediaStreamDataFrame(bytes),
                ...encodeMediaStreamEndFrame(bytes.length),
              ],
              200,
              headers: <String, String>{
                'content-type': 'application/octet-stream',
                'x-media-content-type': 'application/zip',
                mediaStreamFramingHeader: mediaStreamFramingVersion,
                mediaStreamContentLengthHeader: '${bytes.length}',
              },
            );
          }
          return http.Response('unexpected', 404);
        }),
        commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
      );

      final releaseDir = Directory(
        path.join(harness.dataDirectory.path, 'qb', 'multidisc'),
      );
      await releaseDir.create(recursive: true);
      await File(path.join(releaseDir.path, 'Disc1.zip'))
          .writeAsBytes(disc1Bytes);
      await File(path.join(releaseDir.path, 'Disc2.zip'))
          .writeAsBytes(disc2Bytes);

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
                'hash': 'hash-multidisc',
                'name': '[RJ910001] Multi Disc',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': 'qb/multidisc',
                'save_path': 'qb',
              },
            ]),
            200,
          );
        }),
      );
      addTearDown(qbClient.close);

      final worker = harness.buildWorker(qbittorrentClient: qbClient);
      harness.insertRequest(
        remoteRequestId: 'req_md_qb',
        externalId: 'RJ910001',
        title: 'Multi Disc QB',
        status: 'downloading',
        progressPercent: 50,
        downloadId: 'hash-multidisc',
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_md_qb',
          'downloadId': 'hash-multidisc',
          'request': <String, Object?>{
            'externalId': 'RJ910001',
            'title': 'Multi Disc QB',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        nextRunAt: dueAt,
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_md_qb')!.status, 'completed');
      final qbWork = db.works.findByExternalId('RJ910001')!;
      expect(qbWork.trackCount, 2);
      final qbAudioPayloads =
          Directory(path.join(harness.asmrDirectory.path, qbWork.relativePath))
              .listSync()
              .whereType<File>()
              .where((file) => file.path.toLowerCase().endsWith('.flac'))
              .map((file) => file.readAsBytesSync())
              .toList();
      expect(qbAudioPayloads, hasLength(2));
      expect(
        qbAudioPayloads,
        containsAll(<Matcher>[
          equals(<int>[1, 2, 3, 4]),
          equals(<int>[5, 6, 7, 8]),
        ]),
      );

      harness.insertRequest(
        remoteRequestId: 'req_md_ext',
        providerId: 'ext-multidisc',
        externalId: 'RJ910002',
        title: 'Multi Disc Ext',
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_md_ext',
          'request': <String, Object?>{
            'providerId': 'ext-multidisc',
            'externalId': 'RJ910002',
            'title': 'Multi Disc Ext',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_md_ext')!.status, 'completed');
      expect(db.works.findByExternalId('RJ910002')!.trackCount, 2);
    });

    test('fails closed terminally on cumulative archive file/byte quota and archive count cap', () async {
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'quota',
        commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
      );
      final fileQuotaDir = Directory(
        path.join(harness.dataDirectory.path, 'qb', 'files'),
      );
      final byteQuotaDir = Directory(
        path.join(harness.dataDirectory.path, 'qb', 'bytes'),
      );
      final countCapDir = Directory(
        path.join(harness.dataDirectory.path, 'qb', 'count'),
      );
      await fileQuotaDir.create(recursive: true);
      await byteQuotaDir.create(recursive: true);
      await countCapDir.create(recursive: true);

      for (final name in const <String>['Disc1.zip', 'Disc2.zip']) {
        final bytes = ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile.bytes('01.mp3', <int>[1]))
            ..addFile(ArchiveFile.bytes('02.mp3', <int>[2])),
        );
        await File(path.join(fileQuotaDir.path, name)).writeAsBytes(bytes);
      }
      for (final name in const <String>['Disc1.zip', 'Disc2.zip']) {
        final bytes = ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile.bytes('01.mp3', List<int>.filled(6, 9))),
        );
        await File(path.join(byteQuotaDir.path, name)).writeAsBytes(bytes);
      }
      for (final name in const <String>['p1.zip', 'p2.zip', 'p3.zip']) {
        final bytes = ZipEncoder().encode(
          Archive()..addFile(ArchiveFile.bytes('01.mp3', <int>[1])),
        );
        await File(path.join(countCapDir.path, name)).writeAsBytes(bytes);
      }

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
                'hash': 'hash-file-quota',
                'name': '[RJ920001] File Quota',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': 'qb/files',
                'save_path': 'qb',
              },
              <String, Object?>{
                'hash': 'hash-byte-quota',
                'name': '[RJ920002] Byte Quota',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': 'qb/bytes',
                'save_path': 'qb',
              },
              <String, Object?>{
                'hash': 'hash-count-cap',
                'name': '[RJ920003] Count Cap',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': 'qb/count',
                'save_path': 'qb',
              },
            ]),
            200,
          );
        }),
      );
      addTearDown(qbClient.close);

      void enqueuePoll(String requestId, String externalId, String hash) {
        harness.insertRequest(
          remoteRequestId: requestId,
          externalId: externalId,
          status: 'downloading',
          progressPercent: 50,
          downloadId: hash,
        );
        harness.database.jobs.enqueue(
          jobType: 'poll_download',
          payload: <String, Object?>{
            'remoteRequestId': requestId,
            'downloadId': hash,
            'request': <String, Object?>{
              'externalId': externalId,
              'title': requestId,
              'requestedBy': 'tester',
            },
            'pollCount': 0,
          },
          maxAttempts: 5,
          nextRunAt: dueAt,
        );
      }

      enqueuePoll('req_file_quota', 'RJ920001', 'hash-file-quota');
      final fileWorker = harness.buildWorker(
        qbittorrentClient: qbClient,
        archiveQuotas: const ArchiveQuotas(
          maxFiles: 3,
          maxUncompressedBytes: 1024,
        ),
        maxArchiveCount: 10,
      );
      expect(await fileWorker.processNextAvailable(), isTrue);
      expect(
        harness.database.requests.findById('req_file_quota')!.error,
        contains('maximum file count'),
      );
      expect(
        harness.database.jobs
            .listRecent()
            .firstWhere((j) => j.payload['remoteRequestId'] == 'req_file_quota')
            .attempts,
        1,
      );

      enqueuePoll('req_byte_quota', 'RJ920002', 'hash-byte-quota');
      final byteWorker = harness.buildWorker(
        qbittorrentClient: qbClient,
        archiveQuotas: const ArchiveQuotas(
          maxFiles: 10,
          maxUncompressedBytes: 10,
        ),
        maxArchiveCount: 10,
      );
      expect(await byteWorker.processNextAvailable(), isTrue);
      expect(
        harness.database.requests.findById('req_byte_quota')!.error,
        contains('uncompressed size quota'),
      );
      expect(
        harness.database.jobs
            .listRecent()
            .firstWhere((j) => j.payload['remoteRequestId'] == 'req_byte_quota')
            .attempts,
        1,
      );

      enqueuePoll('req_count_cap', 'RJ920003', 'hash-count-cap');
      final countWorker = harness.buildWorker(
        qbittorrentClient: qbClient,
        archiveQuotas: const ArchiveQuotas(
          maxFiles: 100,
          maxUncompressedBytes: 1024,
        ),
        maxArchiveCount: 2,
      );
      expect(await countWorker.processNextAvailable(), isTrue);
      expect(
        harness.database.requests.findById('req_count_cap')!.error,
        contains('maximum archive count'),
      );
      expect(
        harness.database.jobs
            .listRecent()
            .firstWhere((j) => j.payload['remoteRequestId'] == 'req_count_cap')
            .attempts,
        1,
      );
    });

    test('rejects symlinked download paths inside DATA_DIR when RemotePathMapper is configured', () async {
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'sym',
        commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
      );
      final qbDir = Directory(path.join(harness.dataDirectory.path, 'qb'));
      final realDir = Directory(path.join(qbDir.path, 'real_dir'));
      await realDir.create(recursive: true);

      final zipBytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('01.mp3', <int>[1, 2, 3])),
      );
      final realZip = File(path.join(qbDir.path, 'real_release.zip'));
      await realZip.writeAsBytes(zipBytes);
      await File(path.join(realDir.path, '01.mp3')).writeAsBytes(<int>[1, 2]);

      final linkedZipPath = path.join(qbDir.path, 'linked_release.zip');
      final linkedDirPath = path.join(qbDir.path, 'linked_dir');
      var linkCreated = false;
      try {
        await Link(linkedZipPath).create(realZip.path);
        await Link(linkedDirPath).create(realDir.path);
        linkCreated = true;
      } on FileSystemException {
        // Windows without Developer Mode/elevation may disallow symlinks.
      }
      if (!linkCreated) {
        return;
      }

      final mapper = RemotePathMapper(
        mappings: const <RemotePathMapping>[
          RemotePathMapping(
            host: 'qbittorrent',
            remotePrefix: '/remote',
            localPrefix: 'wrong_prefix',
          ),
          RemotePathMapping(
            host: 'qbittorrent',
            remotePrefix: '/remote/downloads',
            localPrefix: 'qb',
          ),
        ],
        allowedLocalRoot: harness.dataDirectory,
      );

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
                'hash': 'hash-sym-file',
                'name': '[RJ930001] Sym File',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': '/remote/downloads/linked_release.zip',
                'save_path': '/remote/downloads',
              },
              <String, Object?>{
                'hash': 'hash-sym-dir',
                'name': '[RJ930002] Sym Dir',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': '/remote/downloads/linked_dir/01.mp3',
                'save_path': '/remote/downloads',
              },
            ]),
            200,
          );
        }),
      );
      addTearDown(qbClient.close);

      final worker = harness.buildWorker(
        qbittorrentClient: qbClient,
        remotePathMapper: mapper,
      );
      for (final entry in const <(String, String, String)>[
        ('req_sym_file', 'RJ930001', 'hash-sym-file'),
        ('req_sym_dir', 'RJ930002', 'hash-sym-dir'),
      ]) {
        harness.insertRequest(
          remoteRequestId: entry.$1,
          externalId: entry.$2,
          status: 'downloading',
          progressPercent: 50,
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
          maxAttempts: 5,
          nextRunAt: dueAt,
        );
      }

      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);

      for (final requestId in const <String>['req_sym_file', 'req_sym_dir']) {
        final requestRecord = harness.database.requests.findById(requestId)!;
        expect(requestRecord.status, 'failed');
        expect(requestRecord.error, contains('symlink'));
        final jobRecord = harness.database.jobs.listRecent().firstWhere(
          (job) => job.payload['remoteRequestId'] == requestId,
        );
        expect(jobRecord.status, 'failed');
        expect(jobRecord.attempts, 1);
      }
    });

    test('stops archive extraction batch cleanly when request is cancelled mid-batch', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final archive1 = File(path.join(tempDir.path, 'batch_1.zip'));
      final archive2 = File(path.join(tempDir.path, 'batch_2.zip'));
      await archive1.writeAsBytes(
        ZipEncoder().encode(
          Archive()..addFile(ArchiveFile.bytes('01.mp3', <int>[1, 2])),
        ),
      );
      await archive2.writeAsBytes(
        ZipEncoder().encode(
          Archive()..addFile(ArchiveFile.bytes('02.mp3', <int>[3, 4])),
        ),
      );

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'batch_cancel',
        database: db,
        commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
      );
      final batchDir = Directory(
        path.join(harness.dataDirectory.path, 'qb', 'batch_cancel'),
      );
      await batchDir.create(recursive: true);
      await archive1.copy(path.join(batchDir.path, '01.zip'));
      await archive2.copy(path.join(batchDir.path, '02.zip'));

      var extractCalls = 0;
      final sessionWorker = JobWorker(
        database: db,
        dataDirectory: harness.dataDirectory,
        extensionService: harness.extensionService,
        runnerClient: harness.runnerClient,
        libraryPromotionService: harness.libraryPromotionService,
        webhookDispatcher: harness.webhookDispatcher,
        qbittorrentClient: QbittorrentClient(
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
                  'hash': 'hash-batch-cancel',
                  'name': '[RJ940001] Batch Cancel',
                  'state': 'uploading',
                  'category': 'asmr',
                  'progress': 1.0,
                  'content_path': 'qb/batch_cancel',
                  'save_path': 'qb',
                },
              ]),
              200,
            );
          }),
        ),
        archiveExtractor: _CancellingArchiveExtractor(
          onExtract: () async {
            extractCalls += 1;
            db.requests.updateProgress(
              remoteRequestId: 'req_batch_cancel',
              status: 'cancelled',
              progressPercent: 50,
              stage: 'cancelled',
            );
          },
        ),
      );
      addTearDown(sessionWorker.qbittorrentClient!.close);

      harness.insertRequest(
        remoteRequestId: 'req_batch_cancel',
        externalId: 'RJ940001',
        status: 'downloading',
        progressPercent: 50,
        downloadId: 'hash-batch-cancel',
      );
      final job = db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_batch_cancel',
          'downloadId': 'hash-batch-cancel',
          'request': <String, Object?>{
            'externalId': 'RJ940001',
            'title': 'Batch Cancel',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        nextRunAt: dueAt,
      );
      expect(await sessionWorker.processNextAvailable(), isTrue);
      // Only the first archive is extracted before cancellation aborts the second.
      expect(extractCalls, 1);
      expect(db.requests.findById('req_batch_cancel')!.status, 'cancelled');
      expect(
        db.jobs.listRecent().firstWhere((j) => j.id == job.id).status,
        'cancelled',
      );
    });

    test('deduplicates ArchiveDownloadPlan prefix collisions and rejects duplicate FileTreeDownloadPlan paths', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final extDir = Directory(path.join(tempDir.path, 'plan_dedup_ext'));
      await extDir.create(recursive: true);
      final extFile = File(path.join(extDir.path, 'ext.px'));
      final pxBytes = <int>[1, 2, 3];
      await extFile.writeAsBytes(pxBytes);
      final sha = sha256.convert(pxBytes).toString();
      db.extensions.upsertDiscoveredExtension(
        id: 'ext-plan',
        repoId: 'repo-1',
        name: 'Plan Ext',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/ext.px',
        sha256: sha,
        allowedHosts: const <String>['audio.example.com'],
        jpProxyPolicy: JpProxyPolicy.never,
        contentRating: 'safe',
        capabilities: const <String>['download'],
      );
      db.extensions.setArtifactPath('ext-plan', extFile.path);
      db.extensions.approveExtension('ext-plan', sha);

      final zipA = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('01.flac', <int>[1, 1])),
      );
      final zipB = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('02.flac', <int>[2, 2])),
      );
      final zipC = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('03.flac', <int>[3, 3])),
      );

      var activePlan = <String, Object?>{
        'kind': 'archive',
        'volumes': <Map<String, Object?>>[
          <String, Object?>{
            'filename': '002_part.zip',
            'url': 'https://audio.example.com/a.zip',
          },
          <String, Object?>{
            'filename': 'part.zip',
            'url': 'https://audio.example.com/b.zip',
          },
          <String, Object?>{
            'filename': 'part.zip',
            'url': 'https://audio.example.com/c.zip',
          },
        ],
      };

      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'plan_dedup',
        database: db,
        runnerHttpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-dedup',
                'sha256': sha,
                'sizeBytes': pxBytes.length,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/download_plan') {
            return http.Response(jsonEncode(activePlan), 200);
          }
          if (request.url.path == '/rpc/v1/media/stream') {
            final url =
                (jsonDecode(request.body) as Map<String, Object?>)['url']
                    as String;
            final bytes = url.endsWith('/a.zip')
                ? zipA
                : (url.endsWith('/b.zip') ? zipB : zipC);
            return http.Response.bytes(
              <int>[
                ...encodeMediaStreamDataFrame(bytes),
                ...encodeMediaStreamEndFrame(bytes.length),
              ],
              200,
              headers: <String, String>{
                'content-type': 'application/octet-stream',
                'x-media-content-type': 'application/zip',
                mediaStreamFramingHeader: mediaStreamFramingVersion,
                mediaStreamContentLengthHeader: '${bytes.length}',
              },
            );
          }
          return http.Response('unexpected', 404);
        }),
        commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
      );
      final worker = harness.buildWorker();

      harness.insertRequest(
        remoteRequestId: 'req_prefix_collision',
        providerId: 'ext-plan',
        externalId: 'RJ950001',
        title: 'Prefix Collision',
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_prefix_collision',
          'request': <String, Object?>{
            'providerId': 'ext-plan',
            'externalId': 'RJ950001',
            'title': 'Prefix Collision',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(
        db.requests.findById('req_prefix_collision')!.status,
        'completed',
        reason: db.requests.findById('req_prefix_collision')!.error,
      );
      expect(db.works.findByExternalId('RJ950001')!.trackCount, 3);

      activePlan = const <String, Object?>{
        'kind': 'file_tree',
        'files': <Map<String, Object?>>[
          <String, Object?>{
            'relativePath': 'tracks/01.flac',
            'url': 'https://audio.example.com/01a.flac',
          },
          <String, Object?>{
            'relativePath': 'tracks/01.FLAC',
            'url': 'https://audio.example.com/01b.flac',
          },
        ],
      };
      harness.insertRequest(
        remoteRequestId: 'req_dup_tree',
        providerId: 'ext-plan',
        externalId: 'RJ950002',
        title: 'Duplicate Tree Path',
      );
      db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 5,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_dup_tree',
          'request': <String, Object?>{
            'providerId': 'ext-plan',
            'externalId': 'RJ950002',
            'title': 'Duplicate Tree Path',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final dupReq = db.requests.findById('req_dup_tree')!;
      expect(dupReq.status, 'failed');
      expect(dupReq.error, contains('duplicate relativePath'));
    });

    test(
      'enforces loose-file quotas in archive-containing download directories',
      () async {
        final harness = JobWorkerHarness.create(
          tempDir: tempDir,
          name: 'loose_quota',
          commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
        );
        final releaseDir = Directory(
          path.join(harness.dataDirectory.path, 'qb', 'mixed'),
        );
        await releaseDir.create(recursive: true);
        await File(path.join(releaseDir.path, 'part1.zip')).writeAsBytes(
          ZipEncoder().encode(
            Archive()..addFile(ArchiveFile.bytes('01.mp3', <int>[1, 2])),
          ),
        );
        await File(path.join(releaseDir.path, 'extra_1.txt'))
            .writeAsBytes(<int>[1, 2, 3, 4, 5, 6]);
        await File(path.join(releaseDir.path, 'extra_2.txt'))
            .writeAsBytes(<int>[1, 2, 3, 4, 5, 6]);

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
                  'hash': 'hash-mixed',
                  'name': '[RJ960001] Mixed Dir',
                  'state': 'uploading',
                  'category': 'asmr',
                  'progress': 1.0,
                  'content_path': 'qb/mixed',
                  'save_path': 'qb',
                },
              ]),
              200,
            );
          }),
        );
        addTearDown(qbClient.close);

        final worker = harness.buildWorker(
          qbittorrentClient: qbClient,
          archiveQuotas: const ArchiveQuotas(
            maxFiles: 2,
            maxUncompressedBytes: 1024,
          ),
        );
        harness.insertRequest(
          remoteRequestId: 'req_loose_count',
          externalId: 'RJ960001',
          status: 'downloading',
          progressPercent: 50,
          downloadId: 'hash-mixed',
        );
        harness.database.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_loose_count',
            'downloadId': 'hash-mixed',
            'request': <String, Object?>{
              'externalId': 'RJ960001',
              'title': 'Mixed Dir',
              'requestedBy': 'tester',
            },
            'pollCount': 0,
          },
          maxAttempts: 5,
          nextRunAt: dueAt,
        );
        expect(await worker.processNextAvailable(), isTrue);
        final failed = harness.database.requests.findById('req_loose_count')!;
        expect(failed.status, 'failed');
        expect(failed.error, contains('quota'));
      },
    );

    test('loose file named 000_<stem> does not collide with extracted archive directory', () async {
      final harness = JobWorkerHarness.create(
        tempDir: tempDir,
        name: 'loose_000_collision',
      );
      final releaseDir = Directory(
        path.join(harness.dataDirectory.path, 'qb', 'collision'),
      );
      await releaseDir.create(recursive: true);
      await File(path.join(releaseDir.path, '000_part'))
          .writeAsBytes(<int>[9, 9, 9]);
      await File(path.join(releaseDir.path, 'part.zip')).writeAsBytes(
        ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile.bytes('01_track.mp3', <int>[1, 2, 3, 4])),
        ),
      );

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
                'hash': 'hash-000-collision',
                'name': '[RJ970001] Loose Collision',
                'state': 'uploading',
                'category': 'asmr',
                'progress': 1.0,
                'content_path': 'qb/collision',
                'save_path': 'qb',
              },
            ]),
            200,
          );
        }),
      );
      addTearDown(qbClient.close);

      final worker = harness.buildWorker(qbittorrentClient: qbClient);
      harness.insertRequest(
        remoteRequestId: 'req_000_collision',
        externalId: 'RJ970001',
        status: 'downloading',
        progressPercent: 50,
        downloadId: 'hash-000-collision',
      );
      harness.database.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_000_collision',
          'downloadId': 'hash-000-collision',
          'request': <String, Object?>{
            'externalId': 'RJ970001',
            'title': 'Loose Collision',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        nextRunAt: dueAt,
      );
      expect(await worker.processNextAvailable(), isTrue);
      final completed = harness.database.requests.findById(
        'req_000_collision',
      )!;
      expect(completed.status, 'completed', reason: completed.error);
      expect(
        harness.database.works.findByExternalId('RJ970001')!.trackCount,
        1,
      );
    });
  });
}
