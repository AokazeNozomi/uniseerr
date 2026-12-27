import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:uniseerr_core/arr_server.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

void main() {
  final fixedWidthUtcPattern = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$',
  );

  test('extractWorkCode matches uppercase RJ/BJ/VJ codes', () {
    expect(extractWorkCode('Title [rj01234567] FLAC'), 'RJ01234567');
    expect(extractWorkCode('VJ123456'), 'VJ123456');
    expect(extractWorkCode('BJ65432109'), 'BJ65432109');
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
      final nowFormatted = formatSqliteUtcTimestamp(DateTime.now());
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
      tempDirectory = Directory.systemTemp.createTempSync('arr_extract_');
    });

    tearDown(() {
      if (tempDirectory.existsSync()) {
        tempDirectory.deleteSync(recursive: true);
      }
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
  });

  group('ArrDownloadPoller & CoverCacheService', () {
    late Directory tempDirectory;

    setUp(() {
      tempDirectory = Directory.systemTemp.createTempSync('arr_poller_');
    });

    tearDown(() {
      if (tempDirectory.existsSync()) {
        tempDirectory.deleteSync(recursive: true);
      }
    });

    test('maps SABnzbd failed and qBittorrent error/missingFiles to DownloadFailed and deduplicates progress', () async {
      final sabClient = SabnzbdClient(
        baseUrl: 'http://sab.local:8080',
        apiKey: 'sab-key',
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
      );
      final sabOutcome = await sabPoller.poll(externalId: 'RJ01234567');
      expect(sabOutcome, isA<DownloadFailed>());
      expect((sabOutcome as DownloadFailed).client, 'sabnzbd');
      expect(sabOutcome.errorMessage, contains('CRC error'));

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
  });
}
