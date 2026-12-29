import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

void main() {
  final fixedWidthUtcPattern = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$',
  );

  test('extractWorkCode matches uppercase RJ/BJ/VJ codes including underscore delimiters', () {
    expect(extractWorkCode('Title [rj01234567] FLAC'), 'RJ01234567');
    expect(extractWorkCode('track_rj01234567_flac'), 'RJ01234567');
    expect(extractWorkCode('VJ123456'), 'VJ123456');
    expect(extractWorkCode('BJ65432109'), 'BJ65432109');
    expect(extractWorkCode('XRJ01234567'), isNull);
    expect(extractWorkCode('No code here'), isNull);
  });

  test('decodeRouteParam, ExtensionStatus, and isAdultContentRating', () {
    expect(decodeRouteParam('hello%20world', 'id'), 'hello world');
    expect(
      () => decodeRouteParam('%E0%A4%A', 'id'),
      throwsA(isA<ValidationError>()),
    );
    expect(
      () => decodeRouteParam('bad%0Aid', 'id'),
      throwsA(isA<ValidationError>()),
    );
    expect(
      () => decodeRouteParam('   ', 'id'),
      throwsA(isA<ValidationError>()),
    );

    expect(
      ExtensionStatus.fromWireValue('pending_approval'),
      ExtensionStatus.pendingApproval,
    );
    expect(
      ExtensionStatus.fromWireValue('digest_changed'),
      ExtensionStatus.digestChanged,
    );
    expect(ExtensionStatus.approved.wireValue, 'approved');
    expect(() => ExtensionStatus.fromWireValue('bogus'), throwsFormatException);

    for (final adult in <String>[
      'nsfw',
      'Explicit',
      'EROTICA',
      'adult',
      '18+',
      'r18',
      'mature',
    ]) {
      expect(isAdultContentRating(adult), isTrue, reason: adult);
    }
    expect(isAdultContentRating('safe'), isFalse);
    expect(isAdultContentRating('all'), isFalse);
  });

  group('createArrCoreTables and UTC repository timestamps', () {
    late SqliteDatabaseManager manager;

    setUp(() {
      manager = SqliteDatabaseManager.inMemory();
      manager.migrate(<DatabaseMigration>[
        DatabaseMigration(
          version: 1,
          description: 'arr core tables',
          up: createArrCoreTables,
        ),
      ]);
    });

    tearDown(() {
      manager.close();
    });

    test('writes fixed-width UTC timestamps in Auth, Settings, and FulfillmentRequest repositories', () {
      final auth = AuthRepository(manager);
      auth.createAdminAccount(username: 'admin', passwordHash: 'hash');
      final account = auth.getAdminAccount()!;
      expect(fixedWidthUtcPattern.hasMatch(account.createdAt), isTrue);
      expect(fixedWidthUtcPattern.hasMatch(account.updatedAt), isTrue);

      final expiry = DateTime.utc(2099, 1, 2, 3, 4, 5, 6, 0);
      auth.createSession(
        tokenHash: 'tok',
        username: 'admin',
        expiresAt: expiry,
      );
      final session = auth.findActiveSession('tok')!;
      expect(fixedWidthUtcPattern.hasMatch(session.createdAt), isTrue);

      final settings = SettingsRepository(manager);
      settings.setMany(const <String, String>{'theme': 'dark'});
      final settingRow = manager.database.select(
        "SELECT updated_at FROM app_settings WHERE key = 'theme';",
      );
      expect(
        fixedWidthUtcPattern.hasMatch(settingRow.first['updated_at'] as String),
        isTrue,
      );

      final requests = FulfillmentRequestRepository(manager);
      final nowFormatted = formatSqliteUtcTimestamp(
        DateTime.utc(2026, 1, 1, 0, 0, 0),
      );
      requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req-1',
          providerId: 'ext',
          externalId: 'RJ01234567',
          title: 'Sample',
          requestedBy: 'admin',
          status: 'queued',
          progressPercent: 0,
          stage: 'queued',
          isAdult: false,
          createdAt: nowFormatted,
          updatedAt: nowFormatted,
        ),
      );
      final updated = requests.updateProgress(
        remoteRequestId: 'req-1',
        status: 'downloading',
        progressPercent: 25,
        stage: 'downloading',
      )!;
      expect(fixedWidthUtcPattern.hasMatch(updated.updatedAt), isTrue);

      final jobs = JobQueueRepository(manager);
      final job = jobs.enqueue(
        jobType: 'fulfill_request',
        payload: const <String, Object?>{'remoteRequestId': 'req-1'},
      );
      expect(fixedWidthUtcPattern.hasMatch(job.createdAt), isTrue);
      jobs.cancelForRequest('req-1');
      expect(jobs.listRecent().single.status, 'cancelled');

      final txJob = manager.runInImmediateTransaction((database) {
        return jobs.enqueueInTransaction(
          database,
          jobType: 'fulfill_request',
          payload: const <String, Object?>{'remoteRequestId': 'req-tx'},
        );
      });
      expect(txJob.status, 'pending');
      manager.runInImmediateTransaction((database) {
        jobs.cancelForRequestInTransaction(database, 'req-tx');
      });
      expect(
        jobs.listRecent().firstWhere((item) => item.id == txJob.id).status,
        'cancelled',
      );
      expect(
        () => manager.runInImmediateTransaction((database) {
          jobs.enqueueInTransaction(
            database,
            jobType: 'fulfill_request',
            payload: const <String, Object?>{'remoteRequestId': 'req-rollback'},
          );
          throw StateError('abort');
        }),
        throwsStateError,
      );
      expect(
        jobs.listRecent().any(
          (item) => item.payload['remoteRequestId'] == 'req-rollback',
        ),
        isFalse,
      );
    });

    test('markTranslateRequested, isTranslateRequested, and findActiveByMedia work against fulfillment_requests', () {
      ensureTranslateRequestedColumn(manager.database);
      final requests = FulfillmentRequestRepository(manager);
      final t1 = formatSqliteUtcTimestamp(DateTime.utc(2026, 1, 1, 0, 0, 1));
      final t2 = formatSqliteUtcTimestamp(DateTime.utc(2026, 1, 1, 0, 0, 2));
      final t3 = formatSqliteUtcTimestamp(DateTime.utc(2026, 1, 1, 0, 0, 3));

      FulfillmentRequestRecord buildRecord(
        String id, {
        required String providerId,
        required String externalId,
        required String status,
        required String timestamp,
      }) => FulfillmentRequestRecord(
        remoteRequestId: id,
        providerId: providerId,
        externalId: externalId,
        title: 'Title $id',
        requestedBy: 'admin',
        status: status,
        progressPercent: 0,
        stage: status,
        isAdult: false,
        createdAt: timestamp,
        updatedAt: timestamp,
      );

      requests
        ..insert(
          buildRecord(
            'req-done',
            providerId: 'Ext-A',
            externalId: 'RJ01234567',
            status: 'completed',
            timestamp: t3,
          ),
        )
        ..insert(
          buildRecord(
            'req-old-active',
            providerId: 'Ext-A',
            externalId: 'RJ01234567',
            status: 'queued',
            timestamp: t1,
          ),
        )
        ..insert(
          buildRecord(
            'req-new-active',
            providerId: ' ext-a ',
            externalId: ' rj01234567 ',
            status: 'downloading',
            timestamp: t2,
          ),
        );

      expect(requests.isTranslateRequested('missing'), isFalse);
      expect(requests.isTranslateRequested('req-new-active'), isFalse);

      final active = requests.findActiveByMedia(
        providerId: 'EXT-A',
        externalId: 'rj01234567',
      );
      expect(active?.remoteRequestId, 'req-new-active');

      final excluded = requests.findActiveByMedia(
        providerId: 'EXT-A',
        externalId: 'rj01234567',
        excludeRemoteRequestId: 'req-new-active',
      );
      expect(excluded?.remoteRequestId, 'req-old-active');

      expect(
        requests.findActiveByMedia(providerId: '   ', externalId: 'RJ01234567'),
        isNull,
      );
      expect(
        requests.findActiveByMedia(providerId: 'ext-a', externalId: ''),
        isNull,
      );

      requests.markTranslateRequested('req-new-active');
      expect(requests.isTranslateRequested('req-new-active'), isTrue);
      final updated = requests.findById('req-new-active')!;
      expect(updated.updatedAt, isNot(t2));
    });
  });

  group('setting_redaction', () {
    test(
      'redacts, collects, and merges nested secrets under secret-like keys',
      () {
        final settings = <String, Object?>{
          'endpoint': 'https://example.com',
          'cookies': <Object?>['sid=abc123', 'csrf=xyz789', ''],
          'authTokens': <String, Object?>{
            'access': 'eyJ-access',
            'refresh': 'eyJ-refresh',
            'empty': '',
          },
          'auth': <String, Object?>{'apiToken': 'tok-123', 'username': 'alice'},
        };

        expect(redactSecretSettings(settings), <String, Object?>{
          'endpoint': 'https://example.com',
          'cookies': <Object?>[
            redactedSettingSentinel,
            redactedSettingSentinel,
            '',
          ],
          'authTokens': <String, Object?>{
            'access': redactedSettingSentinel,
            'refresh': redactedSettingSentinel,
            'empty': '',
          },
          'auth': <String, Object?>{
            'apiToken': redactedSettingSentinel,
            'username': 'alice',
          },
        });

        expect(
          collectSecretSettingValues(settings).toList(),
          unorderedEquals(<String>[
            'sid=abc123',
            'csrf=xyz789',
            'eyJ-access',
            'eyJ-refresh',
            'tok-123',
          ]),
        );

        final merged = mergeExtensionSettings(settings, <String, Object?>{
          'endpoint': 'https://updated.example.com',
          'cookies': <Object?>[redactedSettingSentinel, 'csrf=new'],
          'authTokens': <String, Object?>{
            'access': redactedSettingSentinel,
            'refresh': 'eyJ-new',
          },
          'auth': <String, Object?>{
            'apiToken': redactedSettingSentinel,
            'username': 'bob',
          },
          'newApiKey': redactedSettingSentinel,
        });
        expect(merged, <String, Object?>{
          'endpoint': 'https://updated.example.com',
          'cookies': <Object?>['sid=abc123', 'csrf=new'],
          'authTokens': <String, Object?>{
            'access': 'eyJ-access',
            'refresh': 'eyJ-new',
            'empty': '',
          },
          'auth': <String, Object?>{'apiToken': 'tok-123', 'username': 'bob'},
        });

        // maxDepth stops recursion without leaking nested secrets.
        final deep = <String, Object?>{
          'a': <String, Object?>{
            'b': <String, Object?>{'apiToken': 'deep-secret'},
          },
        };
        expect(redactSecretSettings(deep, maxDepth: 2), <String, Object?>{
          'a': <String, Object?>{'b': const <String, Object?>{}},
        });
        expect(collectSecretSettingValues(deep, maxDepth: 2), isEmpty);
      },
    );
  });

  group('ArrRunnerRpcTransport', () {
    test('preserves structured error codes and redacts runner token without injected redactor', () async {
      const token = 'super-secret-runner-token-xyz';
      final mockClient = MockClient((request) async {
        expect(request.headers['x-runner-token'], token);
        final path = request.url.path;
        if (path.endsWith('/forbidden')) {
          return http.Response(
            jsonEncode(<String, Object?>{
              'error': <String, Object?>{
                'code': 'trust_denied',
                'message': 'Digest mismatch for $token',
              },
            }),
            403,
          );
        }
        if (path.endsWith('/conflict')) {
          return http.Response(
            jsonEncode(<String, Object?>{
              'error': <String, Object?>{
                'code': 'already_staged',
                'message': 'Already staged',
              },
            }),
            409,
          );
        }
        if (path.endsWith('/unsupported')) {
          return http.Response(
            jsonEncode(<String, Object?>{
              'error': <String, Object?>{
                'code': 'bad_archive_type',
                'message': 'Unsupported archive',
              },
            }),
            415,
          );
        }
        return http.Response('{}', 200);
      });

      final transport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.local:8099',
        token: token,
        serviceName: 'test-runner',
        httpClient: mockClient,
        maxResponseBytes: 1024 * 1024,
      );
      addTearDown(transport.close);

      await expectLater(
        transport.postJson(const <String>['rpc', 'v1', 'forbidden'], const {}),
        throwsA(
          isA<ForbiddenError>()
              .having((error) => error.code, 'code', 'trust_denied')
              .having(
                (error) => error.message,
                'message',
                allOf(contains('[REDACTED]'), isNot(contains(token))),
              ),
        ),
      );
      await expectLater(
        transport.postJson(const <String>['rpc', 'v1', 'conflict'], const {}),
        throwsA(
          isA<ConflictError>().having(
            (error) => error.code,
            'code',
            'already_staged',
          ),
        ),
      );
      await expectLater(
        transport.postJson(const <String>[
          'rpc',
          'v1',
          'unsupported',
        ], const {}),
        throwsA(
          isA<UnsupportedMediaTypeError>().having(
            (error) => error.code,
            'code',
            'bad_archive_type',
          ),
        ),
      );

      // Even plain transport exceptions must redact token via the shared redactor.
      final failingClient = MockClient((_) async {
        throw http.ClientException('boom with $token');
      });
      final failingTransport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.local:8099',
        token: token,
        serviceName: 'test-runner',
        httpClient: failingClient,
        maxResponseBytes: 1024 * 1024,
      );
      addTearDown(failingTransport.close);
      await expectLater(
        failingTransport.postJson(const <String>[
          'rpc',
          'v1',
          'boom',
        ], const {}),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.message,
            'message',
            allOf(contains('[REDACTED]'), isNot(contains(token))),
          ),
        ),
      );
    });
  });

  group('ArchiveExtractionSession & isTerminalJobError', () {
    late Directory tempDirectory;

    setUp(() {
      tempDirectory = createPackageTestTempDir('arr_extract_');
    });

    test('recognizes .tbz2 and .txz and classifies terminal errors', () {
      expect(
        ArchiveExtractionSession.isSupportedArchivePath('vol1.tbz2'),
        isTrue,
      );
      expect(
        ArchiveExtractionSession.isSupportedArchivePath('vol1.txz'),
        isTrue,
      );
      expect(ArchiveExtractionSession.archiveStem('/tmp/vol1.tbz2'), 'vol1');
      expect(ArchiveExtractionSession.archiveStem('/tmp/vol1.txz'), 'vol1');

      expect(isTerminalJobError(const TerminalJobError('stop')), isTrue);
      expect(isTerminalJobError(const ValidationError('bad')), isTrue);
      expect(
        isTerminalJobError(const UnsupportedMediaTypeError('bad')),
        isTrue,
      );
      expect(isTerminalJobError(const FormatException('bad')), isTrue);
      expect(
        isTerminalJobError(
          const UpstreamError('quota', code: 'archive_quota_exceeded'),
        ),
        isTrue,
      );
      expect(isTerminalJobError(const UpstreamError('transient')), isFalse);
    });

    test(
      'enforces cumulative quotas and calls assertActive before each archive',
      () async {
        final zipOne = File(path.join(tempDirectory.path, 'part1.zip'))
          ..writeAsBytesSync(
            ZipEncoder().encode(
              Archive()..addFile(ArchiveFile.string('a.txt', '12345')),
            ),
          );
        final zipTwo = File(path.join(tempDirectory.path, 'part2.zip'))
          ..writeAsBytesSync(
            ZipEncoder().encode(
              Archive()..addFile(ArchiveFile.string('b.txt', '67890')),
            ),
          );

        final outQuota = Directory(path.join(tempDirectory.path, 'out_quota'));
        const session = ArchiveExtractionSession(
          archiveQuotas: ArchiveQuotas(maxFiles: 2, maxUncompressedBytes: 8),
        );
        await expectLater(
          session.extractAll(
            <File>[zipOne, zipTwo],
            outQuota,
            deleteSourceArchives: false,
          ),
          throwsA(isA<TerminalJobError>()),
        );

        var checks = 0;
        final outCancel = Directory(
          path.join(tempDirectory.path, 'out_cancel'),
        );
        const okSession = ArchiveExtractionSession();
        await expectLater(
          okSession.extractAll(
            <File>[zipOne, zipTwo],
            outCancel,
            deleteSourceArchives: false,
            assertActive: () {
              checks += 1;
              if (checks == 2) {
                throw const ConflictError('Cancelled');
              }
            },
          ),
          throwsA(isA<ConflictError>()),
        );
        expect(checks, 2);
      },
    );

    test(
      'avoids colliding with existing files or directories in extractionRoot',
      () async {
        final zipOne = File(path.join(tempDirectory.path, 'chapter.zip'))
          ..writeAsBytesSync(
            ZipEncoder().encode(
              Archive()..addFile(ArchiveFile.string('page.txt', 'from-zip')),
            ),
          );
        final outDir = Directory(path.join(tempDirectory.path, 'out_collision'))
          ..createSync(recursive: true);
        File(path.join(outDir.path, '000_chapter')).writeAsStringSync('loose');
        Directory(path.join(outDir.path, '000_chapter_1')).createSync();

        const session = ArchiveExtractionSession();
        await session.extractAll(
          <File>[zipOne],
          outDir,
          deleteSourceArchives: false,
        );

        expect(
          File(path.join(outDir.path, '000_chapter')).readAsStringSync(),
          'loose',
        );
        expect(
          File(path.join(outDir.path, '000_chapter_2', 'page.txt'))
              .readAsStringSync(),
          'from-zip',
        );
      },
    );
  });

  group('ArrDownloadPoller & CoverCacheService', () {
    late Directory tempDirectory;

    setUp(() {
      tempDirectory = createPackageTestTempDir('arr_poller_');
    });

    test('maps SABnzbd failed and qBittorrent error/missingFiles to DownloadFailed and deduplicates progress', () async {
      final redactor = SecretRedactor();
      final sabClient = SabnzbdClient(
        baseUrl: 'http://sab.local:8080',
        apiKey: 'sab-key',
        redactor: redactor,
        httpClient: MockClient((_) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'history': <String, Object?>{
                'slots': <Object>[
                  <String, Object?>{
                    'nzo_id': 'nzo-1',
                    'name': 'Work [RJ01234567]',
                    'status': 'Failed',
                    'category': 'asmr',
                    'fail_message': 'CRC error with sab-key',
                  },
                ],
              },
            }),
            200,
          );
        }),
      );
      addTearDown(sabClient.close);

      final sabPoller = ArrDownloadPoller(
        dataDirectory: tempDirectory,
        category: 'asmr',
        sabnzbdClient: sabClient,
        redactor: redactor,
      );
      final sabOutcome = await sabPoller.poll(externalId: 'RJ01234567');
      expect(sabOutcome, isA<DownloadFailed>());
      expect((sabOutcome as DownloadFailed).client, 'sabnzbd');
      expect(sabOutcome.errorMessage, contains('CRC error'));
      expect(sabOutcome.errorMessage, isNot(contains('sab-key')));

      for (final state in <String>['error', 'missingFiles']) {
        final qbtClient = QbittorrentClient(
          baseUrl: 'http://qbt.local:8080',
          username: 'admin',
          password: 'pw',
          httpClient: MockClient((request) async {
            if (request.url.path == '/api/v2/auth/login') {
              return http.Response('Ok.', 200);
            }
            return http.Response(
              jsonEncode(<Object>[
                <String, Object?>{
                  'hash': 'hash-1',
                  'name': 'Work [RJ01234567]',
                  'state': state,
                  'category': 'asmr',
                  'progress': 0.5,
                  'content_path': '',
                  'save_path': '/downloads',
                },
              ]),
              200,
            );
          }),
        );
        addTearDown(qbtClient.close);
        final qbtPoller = ArrDownloadPoller(
          dataDirectory: tempDirectory,
          category: 'asmr',
          qbittorrentClient: qbtClient,
        );
        final outcome = await qbtPoller.poll(
          externalId: 'RJ01234567',
          downloadId: 'hash-1',
        );
        expect(outcome, isA<DownloadFailed>(), reason: state);
      }

      expect(
        ArrDownloadPoller.shouldEmitProgressUpdate(
          previousProgressPercent: null,
          nextProgressPercent: 10,
        ),
        isTrue,
      );
      expect(
        ArrDownloadPoller.shouldEmitProgressUpdate(
          previousProgressPercent: 20.0,
          nextProgressPercent: 20.4,
        ),
        isFalse,
      );
      expect(
        ArrDownloadPoller.shouldEmitProgressUpdate(
          previousProgressPercent: 99.6,
          nextProgressPercent: 100.0,
        ),
        isTrue,
      );
    });

    test(
      'CoverCacheService maps raw HTTP transport errors to UpstreamError',
      () async {
        final service = CoverCacheService(
          coversDirectory: Directory(path.join(tempDirectory.path, 'covers')),
          fetchRunnerMedia: (_) async => throw UnimplementedError(),
          directCoverHostsResolver: () async => const <String>{'s4.anilist.co'},
          publicHttpClient: MockClient((_) async {
            throw const SocketException('connection reset');
          }),
        );
        addTearDown(service.close);

        final token = service.registerCover(
          providerId: 'anilist',
          url: 'https://s4.anilist.co/cover.jpg',
        );
        await expectLater(
          service.fetchCover(token),
          throwsA(isA<UpstreamError>()),
        );
      },
    );

    test(
      'CoverCacheService enforces exactHostOnly for direct cover fetches',
      () async {
        final service = CoverCacheService(
          coversDirectory: Directory(path.join(tempDirectory.path, 'covers')),
          fetchRunnerMedia: (_) async => throw UnimplementedError(),
          directCoverHostsResolver: () async => const <String>{'s4.anilist.co'},
          publicHttpClient: MockClient((_) async {
            return http.Response('unexpected', 200);
          }),
        );
        addTearDown(service.close);

        final token = service.registerCover(
          providerId: 'anilist',
          url: 'https://evil.s4.anilist.co/cover.jpg',
        );
        await expectLater(
          service.fetchCover(token),
          throwsA(isA<ForbiddenError>()),
        );
      },
    );

    test(
      'CoverCacheService fails closed when directCoverHostsResolver is omitted',
      () async {
        final service = CoverCacheService(
          coversDirectory: Directory(path.join(tempDirectory.path, 'covers')),
          fetchRunnerMedia: (_) async => throw UnimplementedError(),
          publicHttpClient: MockClient((_) async {
            return http.Response('unexpected', 200);
          }),
        );
        addTearDown(service.close);

        final token = service.registerCover(
          providerId: 'anilist',
          url: 'https://s4.anilist.co/cover.jpg',
        );
        await expectLater(
          service.fetchCover(token),
          throwsA(isA<ForbiddenError>()),
        );
      },
    );

    test('CoverCacheService supports readCachedCover, storeCachedCover validation, and singleflight getOrComputeCachedCover', () async {
      final service = CoverCacheService(
        coversDirectory: Directory(
          path.join(tempDirectory.path, 'covers_compute'),
        ),
        fetchRunnerMedia: (_) async => throw UnimplementedError(),
        maxCoverBytes: 64,
      );
      addTearDown(service.close);

      final pngBytes = Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
        0x00,
        0x00,
        0x0D,
      ]);
      final token = sha256Hex('cover-compute-1');
      expect(await service.readCachedCover(token), isNull);
      await expectLater(
        service.readCachedCover('not-a-valid-token'),
        throwsA(isA<ValidationError>()),
      );
      await expectLater(
        service.storeCachedCover(
          token,
          Uint8List.fromList(utf8.encode('<svg></svg>')),
        ),
        throwsA(isA<UpstreamError>()),
      );
      await expectLater(
        service.storeCachedCover(token, Uint8List(65)),
        throwsA(isA<UpstreamError>()),
      );

      final gate = Completer<Uint8List?>();
      var loaderCalls = 0;
      final firstCall = service.getOrComputeCachedCover(token, () {
        loaderCalls += 1;
        return gate.future;
      });
      final secondCall = service.getOrComputeCachedCover(token, () {
        loaderCalls += 1;
        return gate.future;
      });
      gate.complete(pngBytes);
      final results = await Future.wait<CachedCoverImage?>(
        <Future<CachedCoverImage?>>[firstCall, secondCall],
      );
      expect(loaderCalls, 1);
      expect(results[0]?.contentType, 'image/png');
      expect(results[1]?.bytes, pngBytes);

      // Subsequent reads hit disk cache without invoking loader again.
      final cached = await service.getOrComputeCachedCover(token, () async {
        loaderCalls += 1;
        return null;
      });
      expect(loaderCalls, 1);
      expect(cached?.contentType, 'image/png');
      expect((await service.readCachedCover(token))?.bytes, pngBytes);
    });
  });

  test('setting redaction matches header keys and skips metadata tokens', () {
    for (final key in const <String>[
      'authorization',
      'x-api-key',
      'api-key',
      'passphrase',
      'private_key',
      'credential',
    ]) {
      expect(isSecretLikeSettingKey(key), isTrue, reason: key);
    }

    final collected = collectSecretSettingValues(<String, Object?>{
      'tokenType': 'Bearer',
      'cookieMode': 'manual-sync',
      'authorization': 'Bearer',
      'authorizationHeader': 'Bearer sk-live-authorization-header',
      'cookieHeader': 'session=live-cookie-header-value',
      'credentials': <String, Object?>{
        'header': 'X-Auth-Token',
        'hint': 'Paste key',
        'type': 'custom_v1',
        'value': 'nested-secret-credential',
      },
      'shortToken': '12345',
      'apiKey': 'super-secret-value',
      'passphrase': 'vault-passphrase-123',
      'cookies': <String, Object?>{
        'session_id': 'long-session-cookie-value',
        'cookieName': 'SESSIONID',
      },
    }).toList();
    expect(
      collected,
      containsAll(<String>[
        'super-secret-value',
        'vault-passphrase-123',
        'long-session-cookie-value',
        'Bearer sk-live-authorization-header',
        'session=live-cookie-header-value',
        'nested-secret-credential',
      ]),
    );
    expect(collected, isNot(contains('Bearer')));
    expect(collected, isNot(contains('manual-sync')));
    expect(collected, isNot(contains('12345')));
    expect(collected, isNot(contains('SESSIONID')));
    expect(collected, isNot(contains('X-Auth-Token')));
    expect(collected, isNot(contains('Paste key')));
    expect(collected, isNot(contains('custom_v1')));
  });

  test('JobQueueRepository handles malformed payload_json defensively', () {
    final manager = SqliteDatabaseManager.inMemory();
    addTearDown(manager.close);
    createArrCoreTables(manager.database);
    final fixedNow = DateTime.utc(2026, 2, 1, 12, 0, 0);
    final ts = formatSqliteUtcTimestamp(fixedNow);
    manager.database.execute(
      'INSERT INTO job_queue (job_type, payload_json, status, attempts, '
      'max_attempts, next_run_at, created_at, updated_at) '
      "VALUES ('download', '{not-json', 'running', 3, 3, ?, ?, ?);",
      <Object?>[ts, ts, ts],
    );

    final jobs = JobQueueRepository(manager);
    expect(jobs.listRecent().single.payload, isEmpty);
    final recovered = jobs.recoverInterruptedJobsWithFailedRequests(
      now: fixedNow,
    );
    expect(recovered.recoveredCount, 1);
    expect(recovered.failedRequests, isEmpty);
  });

  test('ArrRunnerRpcTransport and WebhookDispatcher stay unconfigured without secrets', () {
    final transport = ArrRunnerRpcTransport(
      baseUrl: 'http://runner:8081',
      token: '',
      serviceName: 'test-runner',
      maxResponseBytes: 1024,
    );
    addTearDown(transport.close);
    expect(transport.isConfigured, isFalse);

    final dispatcher = WebhookDispatcher(
      webhookUrl: 'http://uniseerr:5055/hook',
      webhookSecret: '',
      instanceId: 'inst-1',
    );
    addTearDown(dispatcher.close);
    expect(dispatcher.isConfigured, isFalse);
  });

  test('registerArrSystemDocsRoutes HTML-escapes appName in title', () async {
    final manager = SqliteDatabaseManager.inMemory();
    addTearDown(manager.close);
    createArrCoreTables(manager.database);
    final authService = AuthService(
      config: _TestArrAuthConfig(),
      authRepository: AuthRepository(manager),
      passwordHasher: _FakePasswordHasher(),
      clock: () => DateTime.utc(2026, 1, 1),
    );
    final router = Router();
    final registry = RouteRegistry(router: router, authService: authService);
    registerArrSystemDocsRoutes(
      appName: '<script>alert("x")</script>',
      registry: registry,
      systemStatusProvider: () => const <String, Object?>{'ok': true},
      summaryProvider: () => const <String, Object?>{'ok': true},
    );

    final session = await authService.setupAdmin(
      request: shelf.Request(
        'POST',
        Uri.parse('https://app.example.com/setup'),
      ),
      username: 'admin',
      password: 'strong-password-123',
    );
    final sessionHeaders = <String, String>{
      'cookie': session.setCookieHeader.split(';').first,
    };

    final handler = const shelf.Pipeline()
        .addMiddleware(domainErrorMiddleware())
        .addHandler(router.call);

    final apiKeyDenied = await handler(
      shelf.Request(
        'GET',
        Uri.parse('https://app.example.com/api-docs'),
        headers: const <String, String>{'x-api-key': 'test-key'},
      ),
    );
    expect(apiKeyDenied.statusCode, 403);
    expect(
      (jsonDecode(await apiKeyDenied.readAsString())
          as Map<String, Object?>)['error'],
      containsPair('code', 'api_key_scope_denied'),
    );

    final statusAllowed = await handler(
      shelf.Request(
        'GET',
        Uri.parse('https://app.example.com/api/v1/system/status'),
        headers: const <String, String>{'x-api-key': 'test-key'},
      ),
    );
    expect(statusAllowed.statusCode, 200);

    final summaryDenied = await handler(
      shelf.Request(
        'GET',
        Uri.parse('https://app.example.com/api/v1/system/summary'),
        headers: const <String, String>{'x-api-key': 'test-key'},
      ),
    );
    expect(summaryDenied.statusCode, 403);

    final response = await handler(
      shelf.Request(
        'GET',
        Uri.parse('https://app.example.com/api-docs'),
        headers: sessionHeaders,
      ),
    );
    final html = await response.readAsString();
    expect(
      html,
      contains('&lt;script&gt;alert(&quot;x&quot;)&lt;&#47;script&gt;'),
    );
    expect(html, isNot(contains('<script>alert')));
  });

  test('SwaggerDocsHandler caches OpenAPI YAML and enforces asset allowlist and symlink safety', () async {
    final tempDir = createPackageTestTempDir('swagger_docs_');
    final specFile = File(path.join(tempDir.path, 'openapi.yaml'))
      ..writeAsStringSync('openapi: 3.1.0\ninfo:\n  title: Test\n');
    final swaggerDir = Directory(path.join(tempDir.path, 'swagger-ui'))
      ..createSync(recursive: true);
    File(path.join(swaggerDir.path, 'swagger-ui.css'))
        .writeAsStringSync('body { color: black; }');
    File(path.join(swaggerDir.path, 'other.txt')).writeAsStringSync('nope');

    final docs = SwaggerDocsHandler(
      title: 'Test API',
      staticDirectory: tempDir.path,
      openApiSpecPath: specFile.path,
    );

    final firstYaml = await docs.openApiResponse();
    expect(await firstYaml.readAsString(), contains('openapi: 3.1.0'));
    await specFile.delete();
    final cachedYaml = await docs.openApiResponse();
    expect(await cachedYaml.readAsString(), contains('openapi: 3.1.0'));

    final css = await docs.assetResponse('swagger-ui.css');
    expect(css.statusCode, 200);
    expect(css.headers['content-type'], 'text/css; charset=utf-8');
    expect(css.headers['x-content-type-options'], 'nosniff');

    await expectLater(
      docs.assetResponse('other.txt'),
      throwsA(isA<NotFoundError>()),
    );
    await expectLater(
      docs.assetResponse('..%2fopenapi.yaml'),
      throwsA(isA<NotFoundError>()),
    );

    final outsideSecret = File(path.join(tempDir.path, 'secret.js'))
      ..writeAsStringSync('console.log("secret")');
    final link = Link(path.join(swaggerDir.path, 'swagger-ui-bundle.js'));
    var linkCreated = false;
    try {
      await link.create(outsideSecret.path);
      linkCreated = true;
    } on FileSystemException {
      // Windows without Developer Mode / elevated symlink privilege may disallow links.
    }
    if (linkCreated) {
      await expectLater(
        docs.assetResponse('swagger-ui-bundle.js'),
        throwsA(isA<ForbiddenError>()),
      );
    }
  });

  test('registerExtensionSettingsRoutes and ArrRunnerCatalogClient honor shared contracts', () async {
    final manager = SqliteDatabaseManager.inMemory();
    addTearDown(manager.close);
    createArrCoreTables(manager.database);
    final settingsRepo = SettingsRepository(manager);
    final authService = AuthService(
      config: _TestArrAuthConfig(),
      authRepository: AuthRepository(manager),
      passwordHasher: _FakePasswordHasher(),
      clock: () => DateTime.utc(2026, 1, 1),
    );
    final router = Router();
    final registry = RouteRegistry(router: router, authService: authService);
    registerExtensionSettingsRoutes(
      registry: registry,
      listRepositories: () => const <Map<String, Object?>>[],
      createRepository: (body) => <String, Object?>{'id': 'r1', ...body},
      deleteRepository: (_) {},
      syncRepository: (_) => const <Map<String, Object?>>[],
      listExtensions: () => const <Map<String, Object?>>[],
      installExtension: (id) => <String, Object?>{'id': id},
      approveExtension: (id, {required expectedSha256}) => <String, Object?>{
        'id': id,
        'sha256': expectedSha256,
      },
      disableExtension: (id) => <String, Object?>{'id': id, 'disabled': true},
      updateExtensionSettings: (id, updates) => <String, Object?>{
        'id': id,
        'settings': updates,
      },
      getSettings: settingsRepo.getAll,
      saveSettings: settingsRepo.setMany,
    );

    final session = await authService.setupAdmin(
      request: shelf.Request(
        'POST',
        Uri.parse('https://app.example.com/setup'),
      ),
      username: 'admin',
      password: 'strong-password-123',
    );
    final sessionHeaders = <String, String>{
      'cookie': session.setCookieHeader.split(';').first,
      'content-type': 'application/json',
    };

    final handler = const shelf.Pipeline()
        .addMiddleware(domainErrorMiddleware())
        .addHandler(router.call);
    final apiKeyDenied = await handler(
      shelf.Request(
        'PUT',
        Uri.parse('https://app.example.com/api/v1/settings'),
        headers: const <String, String>{
          'x-api-key': 'test-key',
          'content-type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{'theme': 'dark'}),
      ),
    );
    expect(apiKeyDenied.statusCode, 403);

    final rejected = await handler(
      shelf.Request(
        'PUT',
        Uri.parse('https://app.example.com/api/v1/settings'),
        headers: sessionHeaders,
        body: jsonEncode(<String, Object?>{'authorization': 'secret'}),
      ),
    );
    expect(rejected.statusCode, 400);

    final saved = await handler(
      shelf.Request(
        'PUT',
        Uri.parse('https://app.example.com/api/v1/settings'),
        headers: sessionHeaders,
        body: jsonEncode(<String, Object?>{'theme': 'dark'}),
      ),
    );
    expect(saved.statusCode, 200);
    expect(settingsRepo.get('theme'), 'dark');

    final redactor = SecretRedactor();
    final transport = ArrRunnerRpcTransport(
      baseUrl: 'http://runner:8081',
      token: 'runner-tok',
      serviceName: 'test-runner',
      redactor: redactor,
      maxResponseBytes: 4096,
      httpClient: MockClient((request) async {
        expect(request.url.path, '/rpc/v1/sessions/browse');
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Object>[
              <String, Object?>{
                'providerId': 'ext',
                'externalId': '1',
                'title': 'Work',
                'contentRating': 'unknown',
              },
            ],
            'hasMore': true,
          }),
          200,
        );
      }),
    );
    addTearDown(transport.close);
    final catalog = ArrRunnerCatalogClient(transport);
    final page = await catalog.browse(
      stagedId: 'ext_1',
      mode: 'popular',
      settings: const <String, Object?>{
        'apiKey': 'ephemeral-extension-secret',
        'tokenType': 'Bearer',
      },
    );
    expect(page.hasMore, isTrue);
    expect(page.items.single.title, 'Work');
    expect(
      redactor.redactString('leak ephemeral-extension-secret Bearer'),
      'leak [REDACTED] Bearer',
    );
  });

  group('ArrRunnerRpcTransport.streamMediaToFile & nullable catalog limit', () {
    late Directory tempDirectory;

    setUp(() {
      tempDirectory = createPackageTestTempDir('arr_stream_');
    });

    test('streams multi-chunk binary payload, overwrites destination atomically, and cleans up temp files on overflow/truncation', () async {
      final chunk1 = <int>[0, 1, 2, 3, 4];
      final chunk2 = <int>[5, 6, 7, 8, 9];
      final expectedBytes = <int>[...chunk1, ...chunk2];
      final destination = File(path.join(tempDirectory.path, 'media.bin'));
      await destination.writeAsBytes(const <int>[99, 98, 97]);

      final transport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.local:8099',
        token: 'secret-tok',
        serviceName: 'test-runner',
        maxResponseBytes: 1024,
        httpClient: MockClient.streaming((request, _) async {
          expect(request.url.path, '/rpc/v1/media/stream');
          expect(request.headers['x-runner-token'], 'secret-tok');
          expect(
            request.headers['accept'],
            contains('application/octet-stream'),
          );
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(<List<int>>[
              encodeMediaStreamDataFrame(chunk1),
              encodeMediaStreamDataFrame(chunk2),
              encodeMediaStreamEndFrame(expectedBytes.length),
            ]),
            200,
            headers: <String, String>{
              'content-type': 'application/octet-stream',
              'x-media-content-type': 'audio/flac',
              mediaStreamFramingHeader: mediaStreamFramingVersion,
              mediaStreamContentLengthHeader: '${expectedBytes.length}',
            },
          );
        }),
      );
      addTearDown(transport.close);

      final result = await transport.streamMediaToFile(
        const RunnerFetchMediaRequest(
          url: 'https://cdn.example.com/media.flac',
          allowedHosts: <String>['cdn.example.com'],
          maxBytes: 64,
        ),
        destination,
      );
      expect(result.contentType, 'audio/flac');
      expect(result.sizeBytes, expectedBytes.length);
      expect(await destination.readAsBytes(), expectedBytes);
      expect(
        tempDirectory.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );

      // Oversize stream aborts, deletes temp file, and preserves existing destination.
      final oversizeTransport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.local:8099',
        token: 'secret-tok',
        serviceName: 'test-runner',
        maxResponseBytes: 1024,
        httpClient: MockClient.streaming((_, _) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(<List<int>>[
              encodeMediaStreamDataFrame(List<int>.filled(6, 1)),
              encodeMediaStreamDataFrame(List<int>.filled(6, 2)),
              encodeMediaStreamEndFrame(12),
            ]),
            200,
            headers: const <String, String>{
              'content-type': 'application/octet-stream',
              mediaStreamFramingHeader: mediaStreamFramingVersion,
            },
          );
        }),
      );
      addTearDown(oversizeTransport.close);
      await expectLater(
        oversizeTransport.streamMediaToFile(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/big.bin',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 10,
          ),
          destination,
        ),
        throwsA(
          isA<UpstreamError>().having(
            (e) => e.code,
            'code',
            'response_size_exceeded',
          ),
        ),
      );
      expect(await destination.readAsBytes(), expectedBytes);
      expect(
        tempDirectory.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );

      // Truncated content-length stream fails and deletes temp file.
      final truncatedDestination = File(
        path.join(tempDirectory.path, 'truncated.bin'),
      );
      final truncatedTransport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.local:8099',
        token: 'secret-tok',
        serviceName: 'test-runner',
        maxResponseBytes: 1024,
        httpClient: MockClient.streaming((_, _) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(<List<int>>[
              encodeMediaStreamDataFrame(const <int>[1, 2, 3]),
              encodeMediaStreamEndFrame(3),
            ]),
            200,
            headers: const <String, String>{
              'content-type': 'application/octet-stream',
              mediaStreamFramingHeader: mediaStreamFramingVersion,
              mediaStreamContentLengthHeader: '10',
            },
          );
        }),
      );
      addTearDown(truncatedTransport.close);
      await expectLater(
        truncatedTransport.streamMediaToFile(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/short.bin',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 64,
          ),
          truncatedDestination,
        ),
        throwsA(isA<UpstreamError>()),
      );
      expect(await truncatedDestination.exists(), isFalse);
      expect(
        tempDirectory.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );

      // Non-2xx structured error body maps through mapError and redacts token.
      final errorTransport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.local:8099',
        token: 'secret-tok-redacted',
        serviceName: 'test-runner',
        maxResponseBytes: 1024,
        httpClient: MockClient.streaming((_, _) async {
          return http.StreamedResponse(
            Stream<List<int>>.value(
              utf8.encode(
                jsonEncode(<String, Object?>{
                  'error': <String, Object?>{
                    'code': 'unsupported_media_type',
                    'message': 'bad image secret-tok-redacted',
                  },
                }),
              ),
            ),
            415,
          );
        }),
      );
      addTearDown(errorTransport.close);
      await expectLater(
        errorTransport.streamMediaToFile(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/bad.png',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 64,
            requireRasterImage: true,
          ),
          truncatedDestination,
        ),
        throwsA(
          isA<UnsupportedMediaTypeError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('[REDACTED]'),
              isNot(contains('secret-tok-redacted')),
            ),
          ),
        ),
      );
      // If filesystem setup throws before reading the stream, response.stream is still cancelled.
      final blockingFile = File(path.join(tempDirectory.path, 'not-a-dir'));
      await blockingFile.writeAsString('blocker');
      final cancelled = Completer<void>();
      final controller = StreamController<List<int>>(
        onCancel: () {
          if (!cancelled.isCompleted) {
            cancelled.complete();
          }
        },
      );
      addTearDown(() => controller.close().catchError((Object _) {}));
      final fsFailTransport = ArrRunnerRpcTransport(
        baseUrl: 'http://runner.local:8099',
        token: 'secret-tok',
        serviceName: 'test-runner',
        maxResponseBytes: 1024,
        httpClient: MockClient.streaming((_, _) async {
          return http.StreamedResponse(
            controller.stream,
            200,
            headers: const <String, String>{
              'content-type': 'application/octet-stream',
              mediaStreamFramingHeader: mediaStreamFramingVersion,
              mediaStreamContentLengthHeader: '4',
            },
          );
        }),
      );
      addTearDown(fsFailTransport.close);
      await expectLater(
        fsFailTransport.streamMediaToFile(
          const RunnerFetchMediaRequest(
            url: 'https://cdn.example.com/ok.bin',
            allowedHosts: <String>['cdn.example.com'],
            maxBytes: 64,
          ),
          File(path.join(blockingFile.path, 'child.bin')),
        ),
        throwsA(isA<FileSystemException>()),
      );
      await cancelled.future.timeout(const Duration(seconds: 5));
    });

    test(
      'ArrRunnerCatalogClient omits limit when null and defaults to 24',
      () async {
        final recordedBodies = <String, Map<String, Object?>>{};
        final transport = ArrRunnerRpcTransport(
          baseUrl: 'http://runner.local:8099',
          token: 'tok',
          serviceName: 'test-runner',
          maxResponseBytes: 4096,
          httpClient: MockClient((request) async {
            recordedBodies[request.url.path] =
                jsonDecode(request.body) as Map<String, Object?>;
            return http.Response('{"items":[],"hasMore":false}', 200);
          }),
        );
        addTearDown(transport.close);
        final catalog = ArrRunnerCatalogClient(transport);

        await catalog.browse(stagedId: 'st-1', limit: null);
        expect(
          recordedBodies['/rpc/v1/sessions/browse']!.containsKey('limit'),
          isFalse,
        );
        await catalog.browse(stagedId: 'st-1');
        expect(recordedBodies['/rpc/v1/sessions/browse']!['limit'], 24);

        await catalog.search(stagedId: 'st-1', query: 'q', limit: null);
        expect(
          recordedBodies['/rpc/v1/sessions/search']!.containsKey('limit'),
          isFalse,
        );
        await catalog.search(stagedId: 'st-1', query: 'q');
        expect(recordedBodies['/rpc/v1/sessions/search']!['limit'], 24);
      },
    );
  });

  test(
    'matchesAllowedExtensionHost enforces strict label and wildcard boundaries',
    () {
      // Empty inputs always fail closed.
      expect(
        matchesAllowedExtensionHost('', const <String>['dlsite.com']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('   ', const <String>['dlsite.com']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('dlsite.com', const <String>[]),
        isFalse,
      );

      // Lowercase, trailing dots, and non-wildcard www normalization.
      expect(
        matchesAllowedExtensionHost('WWW.DLSITE.COM.', const <String>[
          'dlsite.com.',
        ]),
        isTrue,
      );
      expect(
        matchesAllowedExtensionHost('dlsite.com', const <String>[
          'www.dlsite.com',
        ]),
        isTrue,
      );
      expect(
        matchesAllowedExtensionHost('maniax.dlsite.com', const <String>[
          'www.dlsite.com',
        ]),
        isTrue,
      );

      // Strict dot-boundary rejection against sibling spoofs and www.<tld>.
      expect(
        matchesAllowedExtensionHost('notdlsite.com', const <String>[
          'dlsite.com',
        ]),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('evil.com', const <String>['www.com']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('dlsite.com', const <String>['com']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('dlsite.jp', const <String>['jp']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('dlsite.com', const <String>['*.com']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('dlsite.com', const <String>['*.com.']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('sub.localhost', const <String>[
          'localhost',
        ]),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('sub.localhost', const <String>[
          '*.localhost',
        ]),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('host.local', const <String>['*.local']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('sub.123', const <String>['*.123']),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('sub.example.com', const <String>[
          '.example.com',
        ]),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('sub.example.com', const <String>[
          '*..example.com',
        ]),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('dlsite.com', const <String>[
          'dlsite.com:443',
        ]),
        isFalse,
      );

      // Wildcards never widen to apex or grandparent domains.
      expect(
        matchesAllowedExtensionHost('a.sub.example.com', const <String>[
          '*.sub.example.com',
        ]),
        isTrue,
      );
      expect(
        matchesAllowedExtensionHost('sub.example.com', const <String>[
          '*.sub.example.com',
        ]),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('example.com', const <String>[
          '*.sub.example.com',
        ]),
        isFalse,
      );
      expect(
        matchesAllowedExtensionHost('www.example.com', const <String>[
          '*.example.com',
        ]),
        isTrue,
      );
      expect(
        matchesAllowedExtensionHost('example.com', const <String>['*']),
        isFalse,
      );

      // IP literals match only exact IP literals, never wildcards or suffixes.
      expect(
        matchesAllowedExtensionHost('1.1.1.1', const <String>['1.1.1.1']),
        isTrue,
      );
      expect(
        matchesAllowedExtensionHost('1.1.1.1', const <String>['*.1.1']),
        isFalse,
      );
    },
  );

  test('JobQueueRepository.enqueue honors explicit now and FulfillmentRequestRepository.updateProgress ratchets isAdult', () {
    final manager = SqliteDatabaseManager.inMemory();
    addTearDown(manager.close);
    manager.migrate(<DatabaseMigration>[
      DatabaseMigration(
        version: 1,
        description: 'arr core tables',
        up: createArrCoreTables,
      ),
    ]);

    final fixedPast = DateTime.utc(2020, 3, 4, 5, 6, 7);
    final fixedPastIso = formatSqliteUtcTimestamp(fixedPast);
    final jobs = JobQueueRepository(manager);
    final job = jobs.enqueue(
      jobType: 'fulfill_request',
      payload: const <String, Object?>{'remoteRequestId': 'req-clock'},
      now: fixedPast,
    );
    expect(job.createdAt, fixedPastIso);
    expect(job.updatedAt, fixedPastIso);
    expect(job.nextRunAt, fixedPast);
    expect(jobs.claimNextDue(now: fixedPast)?.id, job.id);

    final txJob = manager.runInImmediateTransaction(
      (database) => jobs.enqueueInTransaction(
        database,
        jobType: 'fulfill_request',
        payload: const <String, Object?>{'remoteRequestId': 'req-tx-clock'},
        now: fixedPast,
      ),
    );
    expect(txJob.createdAt, fixedPastIso);
    expect(txJob.updatedAt, fixedPastIso);
    expect(txJob.nextRunAt, fixedPast);

    final requests = FulfillmentRequestRepository(manager);
    requests.insert(
      FulfillmentRequestRecord(
        remoteRequestId: 'req-adult',
        providerId: 'ext',
        externalId: 'W-1',
        title: 'Ratchet Work',
        requestedBy: 'alice',
        status: 'queued',
        progressPercent: 0,
        stage: 'queued',
        isAdult: false,
        createdAt: fixedPastIso,
        updatedAt: fixedPastIso,
      ),
    );
    expect(
      requests
          .updateProgress(
            remoteRequestId: 'req-adult',
            status: 'downloading',
            progressPercent: 10,
            stage: 'downloading',
          )!
          .isAdult,
      isFalse,
    );
    expect(
      requests
          .updateProgress(
            remoteRequestId: 'req-adult',
            status: 'downloading',
            progressPercent: 20,
            stage: 'downloading',
            isAdult: false,
          )!
          .isAdult,
      isFalse,
    );
    expect(
      requests
          .updateProgress(
            remoteRequestId: 'req-adult',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            isAdult: true,
          )!
          .isAdult,
      isTrue,
    );
    // Ratchet never downgrades true -> false or true -> null.
    expect(
      requests
          .updateProgress(
            remoteRequestId: 'req-adult',
            status: 'completed',
            progressPercent: 100,
            stage: 'completed',
            isAdult: false,
          )!
          .isAdult,
      isTrue,
    );
    expect(
      requests
          .updateProgress(
            remoteRequestId: 'req-adult',
            status: 'completed',
            progressPercent: 100,
            stage: 'completed',
          )!
          .isAdult,
      isTrue,
    );
  });

  group('Slice 2 regression tests', () {
    test(
      'RunnerCatalogPage parses and emits nextCursor and redacted warnings',
      () {
        const secret = 'runner-catalog-secret-token';
        final redactor = SecretRedactor(<String>[secret]);
        final transport = ArrRunnerRpcTransport(
          baseUrl: 'http://runner.local:8093',
          token: secret,
          serviceName: 'inkarr-runner',
          redactor: redactor,
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          maxResponseBytes: 1024 * 1024,
        );
        addTearDown(transport.close);
        final catalogClient = ArrRunnerCatalogClient(transport);

        final page = catalogClient.decodeCatalogPage(<String, Object?>{
          'items': <Map<String, Object?>>[
            <String, Object?>{
              'providerId': 'ext-a',
              'externalId': 'item-1',
              'title': 'Title 1',
              'creators': const <String>[],
              'tags': const <String>[],
              'contentRating': 'safe',
              'metrics': const <String, Object?>{},
            },
          ],
          'hasMore': true,
          'nextCursor': 'cursor-page-2',
          'warnings': <Object?>['Warning with $secret', '  ', 123],
        });
        expect(page.nextCursor, 'cursor-page-2');
        expect(page.warnings, <String>['Warning with [REDACTED]']);
        final json = page.toJson();
        expect(json['nextCursor'], 'cursor-page-2');
        expect(json['warnings'], <String>['Warning with [REDACTED]']);

        expect(
          () => catalogClient.decodeCatalogPage(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{'providerId': 'ext-a'},
            ],
          }),
          throwsA(isA<UpstreamError>()),
        );
      },
    );

    test(
      'ArrRunnerRpcTransport wraps malformed DTO responses as UpstreamError',
      () async {
        final transport = ArrRunnerRpcTransport(
          baseUrl: 'http://runner.local:8093',
          token: 'tok',
          serviceName: 'test-runner',
          httpClient: MockClient(
            (_) async => http.Response('{"bad":true}', 200),
          ),
          maxResponseBytes: 1024 * 1024,
        );
        addTearDown(transport.close);

        await expectLater(
          transport.stageArtifact(
            const StageArtifactRequest(
              ecosystem: 'aidoku',
              artifactId: 'ext-1',
              expectedSha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              base64Bytes: 'AQID',
            ),
          ),
          throwsA(isA<UpstreamError>()),
        );
        await expectLater(
          transport.fetchMedia(
            const RunnerFetchMediaRequest(
              url: 'https://example.com/a.jpg',
              allowedHosts: <String>['example.com'],
              maxBytes: 1024,
            ),
          ),
          throwsA(isA<UpstreamError>()),
        );
      },
    );

    test('KeigoSubClient maps 409 to ConflictError and 415 to UnsupportedMediaTypeError', () async {
      var statusCode = 409;
      final client = KeigoSubClient(
        baseUrl: 'http://keigosub.local:8080',
        apiKey: 'ks-secret',
        httpClient: MockClient((_) async => http.Response('err', statusCode)),
      );
      addTearDown(client.close);

      await expectLater(
        client.submitJob(externalId: 'w1', targetPath: '/data/w1'),
        throwsA(isA<ConflictError>()),
      );
      statusCode = 415;
      await expectLater(
        client.submitJob(externalId: 'w1', targetPath: '/data/w1'),
        throwsA(isA<UnsupportedMediaTypeError>()),
      );
    });

    test('CoverCacheService.fetchCover redacts errors and deduplicates concurrent fetches', () async {
      const secret = 'cover-fetch-secret-xyz';
      final redactor = SecretRedactor(<String>[secret]);
      final tempDir = createPackageTestTempDir('cover_dedup_');
      final failService = CoverCacheService(
        coversDirectory: Directory(path.join(tempDir.path, 'covers_fail')),
        fetchRunnerMedia: (_) async => throw UnimplementedError(),
        directCoverHostsResolver: () async => const <String>{'s4.anilist.co'},
        redactor: redactor,
        publicHttpClient: MockClient((_) async {
          throw SocketException('failed Authorization: Bearer $secret');
        }),
      );
      addTearDown(failService.close);
      final failToken = failService.registerCover(
        providerId: 'anilist',
        url: 'https://s4.anilist.co/fail.jpg',
      );
      await expectLater(
        failService.fetchCover(failToken),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.message,
            'message',
            allOf(contains('[REDACTED]'), isNot(contains(secret))),
          ),
        ),
      );

      final pngBytes = Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
        0x00,
        0x00,
        0x0D,
      ]);
      final gate = Completer<void>();
      var upstreamCalls = 0;
      final dedupService = CoverCacheService(
        coversDirectory: Directory(path.join(tempDir.path, 'covers_ok')),
        fetchRunnerMedia: (_) async {
          upstreamCalls += 1;
          await gate.future;
          return pngBytes;
        },
      );
      addTearDown(dedupService.close);
      final okToken = dedupService.registerCover(
        providerId: 'ext-a',
        url: 'https://cdn.example.com/ok.png',
        allowedHosts: const <String>['cdn.example.com'],
        useRunner: true,
      );
      final firstFuture = dedupService.fetchCover(okToken);
      final secondFuture = dedupService.fetchCover(okToken);
      gate.complete();
      final results = await Future.wait<CachedCoverImage>(
        <Future<CachedCoverImage>>[firstFuture, secondFuture],
      );
      expect(upstreamCalls, 1);
      expect(results[0].contentType, 'image/png');
      expect(results[1].contentType, 'image/png');
    });
  });
}

final class _FakePasswordHasher implements PasswordHasher {
  @override
  Future<String> hash(String password) async =>
      'fake:${sha256Hex('salt:$password')}';

  @override
  Future<bool> verify(String password, String encodedHash) async =>
      constantTimeEqualsString(
        encodedHash,
        'fake:${sha256Hex('salt:$password')}',
      );

  @override
  Future<bool> verifyWithDummyTiming({
    required String password,
    required String? storedHash,
  }) async {
    if (storedHash == null || storedHash.isEmpty) {
      return false;
    }
    return verify(password, storedHash);
  }
}

final class _TestArrAuthConfig implements ArrAuthConfig {
  @override
  AuthMode get authMode => AuthMode.local;

  @override
  String? get apiKey => 'test-key';

  @override
  String? get publicBaseUrl => 'https://app.example.com';

  @override
  TrustedProxyPolicy get trustedProxyPolicy => TrustedProxyPolicy.parse('');

  @override
  bool get hasValidTrustedProxyPolicy => false;
}
