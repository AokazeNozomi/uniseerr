import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

final List<int> _jpegBytes = <int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
];
final List<int> _pngBytes = <int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
];

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('phonarr_pipeline_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('ArchiveClassifier', () {
    test('matches format mirrors within each distinct variant', () {
      const paths = [
        'bonus/intro.mp3',
        'bonus/intro.wav',
        'wav/01.wav',
        'mp3(no_se)/01.mp3',
        'wav(no_se)/01.wav',
        'mp3(no_se)/02.mp3',
        'mp3(binaural)/01.mp3',
      ];
      expect(ArchiveClassifier.pruneRedundantLossyPaths(paths), [
        'bonus/intro.wav',
        'wav/01.wav',
        'wav(no_se)/01.wav',
        'mp3(no_se)/02.mp3',
        'mp3(binaural)/01.mp3',
      ]);
    });

    test(
      'prunes redundant lossy tracks while preserving distinct variants',
      () {
        const paths = <String>[
          'wav/01_opening.wav',
          'mp3/01_opening.mp3',
          'mp3/02_mirror.mp3',
          'flac/03_whisper.flac',
          '03_whisper.m4a',
          'mp3_no_se/01_opening.mp3',
          '04_track_SEなし.mp3',
          '05_ku100_binaural.mp3',
          '06_bonus_omake.aac',
          'mp3/07_フリートーク.mp3',
          '08_free talk.m4a',
          '09_効果音なし.mp3',
          '10_dummy head.mp3',
        ];
        final kept = ArchiveClassifier.pruneRedundantLossyPaths(paths);
        expect(kept, contains('wav/01_opening.wav'));
        expect(kept, contains('flac/03_whisper.flac'));
        expect(kept, isNot(contains('mp3/01_opening.mp3')));
        expect(kept, isNot(contains('mp3/02_mirror.mp3')));
        expect(kept, isNot(contains('03_whisper.m4a')));
        expect(kept, contains('mp3_no_se/01_opening.mp3'));
        expect(kept, contains('04_track_SEなし.mp3'));
        expect(kept, contains('05_ku100_binaural.mp3'));
        expect(kept, contains('06_bonus_omake.aac'));
        expect(kept, contains('mp3/07_フリートーク.mp3'));
        expect(kept, contains('08_free talk.m4a'));
        expect(kept, contains('09_効果音なし.mp3'));
        expect(kept, contains('10_dummy head.mp3'));
      },
    );

    test('prunes FileTreeDownloadPlan pre-download', () {
      const plan = FileTreeDownloadPlan(
        files: <DownloadTreeFile>[
          DownloadTreeFile(
            relativePath: 'flac/01_track.flac',
            url: 'https://cdn.example.com/01.flac',
          ),
          DownloadTreeFile(
            relativePath: 'mp3/01_track.mp3',
            url: 'https://cdn.example.com/01.mp3',
          ),
          DownloadTreeFile(
            relativePath: 'mp3_no_se/01_track.mp3',
            url: 'https://cdn.example.com/01_nose.mp3',
          ),
        ],
      );
      final pruned = ArchiveClassifier.pruneRedundantLossyDownloadPlan(plan);
      expect(pruned.files.map((file) => file.relativePath).toList(), <String>[
        'flac/01_track.flac',
        'mp3_no_se/01_track.mp3',
      ]);
    });

    test('applies true-script filter and rejects boilerplate names', () {
      expect(
        ArchiveClassifier.classifyPath('scripts/01_track.txt'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('台本/scene1.pdf'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.lrc'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.srt'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.ass'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('01_track.vtt'),
        ClassifiedFileKind.script,
      );
      expect(
        ArchiveClassifier.classifyPath('story.txt'),
        ClassifiedFileKind.script,
      );

      for (final rejected in const <String>[
        'readme.txt',
        'LICENSE.txt',
        'COPYING.txt',
        'credit.txt',
        'CHANGELOG.txt',
        'info.txt',
        '注意事項.txt',
        'はじめにお読みください.txt',
        '利用規約.pdf',
        'クレジット.txt',
      ]) {
        expect(
          ArchiveClassifier.classifyPath(rejected),
          ClassifiedFileKind.ignored,
          reason: '$rejected should be rejected from scripts',
        );
      }

      expect(
        ArchiveClassifier.classifyPath('cover.jpg'),
        ClassifiedFileKind.cover,
      );
      expect(
        ArchiveClassifier.classifyPath('bonus/art01.png'),
        ClassifiedFileKind.extra,
      );
      expect(
        ArchiveClassifier.classifyPath('booklet.pdf'),
        ClassifiedFileKind.extra,
      );
    });
  });

  group('AudioProcessor', () {
    test('invokes expected ffmpeg and metaflac arguments atomically', () async {
      final calls = <(String, List<String>)>[];
      final processor = AudioProcessor(
        commandRunner: (executable, arguments) async {
          calls.add((executable, List<String>.from(arguments)));
          final outputPath = arguments.last;
          if (executable == 'ffmpeg') {
            await File(outputPath).writeAsBytes(<int>[1, 2, 3]);
          }
          return ProcessResult(0, 0, '', '');
        },
      );

      final wavFile = File(path.join(tempDir.path, '01.wav'));
      final flacFile = File(path.join(tempDir.path, '01.flac'));
      await wavFile.writeAsBytes(<int>[0, 1, 2]);
      await processor.transcodeWavToFlac(wavFile, flacFile);
      expect(await flacFile.exists(), isTrue);
      expect(calls.first.$1, 'ffmpeg');
      expect(
        calls.first.$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-f',
          'wav',
          '-i',
          'file:${wavFile.absolute.path}',
          '-c:a',
          'flac',
          '-compression_level',
          '8',
        ]),
      );

      await processor.tagAudioFile(
        flacFile,
        const AudioTrackMetadata(
          title: 'Whi\rsper\n\x00',
          artist: 'VA Name',
          album: 'Album Name',
          albumArtist: 'Circle',
          trackNumber: 1,
        ),
      );
      expect(calls[1].$1, 'metaflac');
      final taggedArg = calls[1].$2.last;
      expect(taggedArg, matches(RegExp(r'\.01\.[0-9a-f]+\.tmp\.flac$')));
      expect(
        calls[1].$2,
        containsAll(<String>[
          '--remove-all-tags',
          '--set-tag=TITLE=Whisper',
          '--set-tag=ARTIST=VA Name',
          '--set-tag=ALBUM=Album Name',
          '--set-tag=ALBUMARTIST=Circle',
          '--set-tag=TRACKNUMBER=1',
          '--',
          taggedArg,
        ]),
      );
      expect(calls[1].$2.sublist(calls[1].$2.length - 2), <String>[
        '--',
        taggedArg,
      ]);
      expect(await flacFile.exists(), isTrue);

      final mp3File = File(path.join(tempDir.path, '02.mp3'));
      await mp3File.writeAsBytes(<int>[3, 4]);
      await processor.tagAudioFile(
        mp3File,
        const AudioTrackMetadata(title: 'Track\r\n2', trackNumber: 2),
      );
      expect(calls[2].$1, 'ffmpeg');
      expect(
        calls[2].$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-i',
          'file:${mp3File.absolute.path}',
          '-id3v2_version',
          '3',
          '-metadata',
          'title=Track2',
        ]),
      );

      final m4aFile = File(path.join(tempDir.path, '03.m4a'));
      await m4aFile.writeAsBytes(<int>[5, 6]);
      await processor.tagAudioFile(
        m4aFile,
        const AudioTrackMetadata(title: 'Track 3'),
      );
      expect(calls[3].$1, 'ffmpeg');
      expect(
        calls[3].$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-i',
          'file:${m4aFile.absolute.path}',
          '-map',
          '0',
          '-c',
          'copy',
        ]),
      );

      final coverSource = File(path.join(tempDir.path, 'cover.png'));
      final folderJpg = File(path.join(tempDir.path, 'folder.jpg'));
      await coverSource.writeAsBytes(_pngBytes);
      await processor.sanitizeCoverToJpeg(coverSource, folderJpg);
      expect(await folderJpg.exists(), isTrue);
      expect(
        calls[4].$2,
        containsAllInOrder(<String>[
          '-protocol_whitelist',
          'file',
          '-i',
          'file:${coverSource.absolute.path}',
          '-frames:v',
          '1',
          '-pix_fmt',
          'yuvj420p',
          '-f',
          'mjpeg',
        ]),
      );

      // Non-raster cover must fail before invoking ffmpeg (H3).
      final badCover = File(path.join(tempDir.path, 'evil.svg'));
      await badCover.writeAsString('<svg></svg>');
      final callsBeforeBadCover = calls.length;
      await expectLater(
        processor.sanitizeCoverToJpeg(badCover, folderJpg),
        throwsA(isA<UnsupportedMediaTypeError>()),
      );
      expect(calls.length, callsBeforeBadCover);

      final oversizedCover = File(path.join(tempDir.path, 'huge.png'));
      final tinyProcessor = AudioProcessor(
        maxCoverInputBytes: 4,
        commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
      );
      await oversizedCover.writeAsBytes(_pngBytes);
      await expectLater(
        tinyProcessor.sanitizeCoverToJpeg(oversizedCover, folderJpg),
        throwsA(isA<ValidationError>()),
      );
    });

    test('enforces subprocess timeout in default runner (H3)', () async {
      final scriptFile = File(
        path.join(tempDir.path, Platform.isWindows ? 'slow.cmd' : 'slow.sh'),
      );
      if (Platform.isWindows) {
        await scriptFile.writeAsString(
          '@echo off\r\nping -n 11 127.0.0.1 >nul\r\n',
        );
      } else {
        await scriptFile.writeAsString('#!/bin/sh\nsleep 10\n');
        await Process.run('chmod', <String>['+x', scriptFile.path]);
      }
      final timeoutProcessor = AudioProcessor(
        metaflacExecutable: scriptFile.path,
        metadataTimeout: const Duration(milliseconds: 250),
      );
      final target = File(path.join(tempDir.path, 'slow.flac'));
      await target.writeAsBytes(<int>[1, 2, 3]);
      await expectLater(
        timeoutProcessor.tagAudioFile(
          target,
          const AudioTrackMetadata(title: 'Timeout Test'),
        ),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.message,
            'message',
            contains('timed out'),
          ),
        ),
      );
    });
  });

  group('AsmrImporter & ExtrasService', () {
    test(
      'imports work atomically and treats KeigoSub failure as non-fatal',
      () async {
        final db = PhonarrDatabase.inMemory();
        addTearDown(db.close);
        final sourceDir = Directory(path.join(tempDir.path, 'source'));
        await Directory(path.join(sourceDir.path, 'wav'))
            .create(recursive: true);
        await Directory(path.join(sourceDir.path, 'mp3'))
            .create(recursive: true);
        await Directory(path.join(sourceDir.path, 'scripts'))
            .create(recursive: true);
        await Directory(path.join(sourceDir.path, 'bonus'))
            .create(recursive: true);

        await File(path.join(sourceDir.path, 'wav', '01_intro.wav'))
            .writeAsBytes(<int>[1, 2]);
        await File(path.join(sourceDir.path, 'mp3', '01_intro.mp3'))
            .writeAsBytes(<int>[3, 4]);
        await File(path.join(sourceDir.path, 'cover.png'))
            .writeAsBytes(_pngBytes);
        await File(path.join(sourceDir.path, 'scripts', '01_intro.txt'))
            .writeAsString('line');
        await File(path.join(sourceDir.path, 'readme.txt'))
            .writeAsString('ignore');
        await File(path.join(sourceDir.path, 'bonus', 'card.jpg'))
            .writeAsBytes(_jpegBytes);
        await File(path.join(sourceDir.path, 'bonus', 'vector.svg'))
            .writeAsString('<svg><script>x()</script></svg>');
        await File(path.join(sourceDir.path, 'bonus', 'fake.jpg'))
            .writeAsString('<html>not a jpg</html>');

        final processor = AudioProcessor(
          commandRunner: (executable, arguments) async {
            if (executable == 'ffmpeg') {
              await File(arguments.last).writeAsBytes(_jpegBytes);
            }
            return ProcessResult(0, 0, '', '');
          },
        );

        final jellyfinNotifier = JellyfinNotifier(
          baseUrl: 'http://jellyfin.local:8096',
          apiKey: 'jf-key',
          debounceDuration: const Duration(hours: 1),
          httpClient: MockClient((_) async => http.Response('', 204)),
        );
        addTearDown(jellyfinNotifier.dispose);

        final keigoSubClient = KeigoSubClient(
          baseUrl: 'http://keigosub.local:8080',
          apiKey: 'ks-key',
          httpClient: MockClient((_) async => http.Response('boom', 500)),
        );
        addTearDown(keigoSubClient.close);

        final asmrDir = Directory(path.join(tempDir.path, 'asmr'));
        final doujinshiDir = Directory(path.join(tempDir.path, 'doujinshi'));
        final importer = AsmrImporter(
          asmrDirectory: asmrDir,
          database: db,
          audioProcessor: processor,
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        );

        final result = await importer.importWork(
          AsmrImportRequest(
            providerId: 'retail',
            externalId: 'RJ01234567',
            workCode: 'RJ01234567',
            title: 'Starlight Whisper',
            circle: 'Quiet Circle',
            voiceActors: const <String>['Alice'],
            sourceDirectory: sourceDir,
          ),
        );

        expect(result.workRecord.trackCount, 1);
        expect(result.workRecord.hasScripts, isTrue);
        expect(result.workRecord.hasExtras, isTrue);
        expect(result.workRecord.extrasCount, 3);
        expect(result.keigosubJobSubmitted, isFalse);
        expect(result.warnings, isNotEmpty);
        expect(jellyfinNotifier.hasPendingRefresh, isTrue);
        expect(
          await File(path.join(result.targetDirectory.path, 'folder.jpg'))
              .exists(),
          isTrue,
        );
        expect(
          await File(
            path.join(result.targetDirectory.path, '_scripts', '01_intro.txt'),
          ).exists(),
          isTrue,
        );
        expect(
          await File(
            path.join(result.targetDirectory.path, '_scripts', 'readme.txt'),
          ).exists(),
          isFalse,
        );

        // ExtrasService safety checks
        final extrasService = ExtrasService(
          asmrDirectory: asmrDir,
          doujinshiDirectory: doujinshiDir,
          database: db,
        );
        final card = await extrasService.readExtraFile(
          'RJ01234567',
          'card.jpg',
        );
        expect(card.isRasterImage, isTrue);
        expect(card.contentType, 'image/jpeg');
        expect(card.contentDisposition, 'inline');
        expect(card.toHeaders()['x-content-type-options'], 'nosniff');
        expect(
          card.toHeaders()['content-security-policy'],
          "default-src 'none'; sandbox",
        );

        final svg = await extrasService.readExtraFile(
          'RJ01234567',
          'vector.svg',
        );
        expect(svg.isRasterImage, isFalse);
        expect(svg.contentType, 'application/octet-stream');
        expect(svg.contentDisposition, contains('attachment'));

        final fakeJpg = await extrasService.readExtraFile(
          'RJ01234567',
          'fake.jpg',
        );
        expect(fakeJpg.isRasterImage, isFalse);
        expect(fakeJpg.contentType, 'application/octet-stream');
        expect(fakeJpg.contentDisposition, contains('attachment'));

        await expectLater(
          extrasService.readExtraFile('RJ01234567', '../folder.jpg'),
          throwsA(isA<ForbiddenError>()),
        );

        // CBZ export includes only verified raster images.
        final cbzBytes = await extrasService.buildExtrasCbzBytes('RJ01234567');
        final decodedArchive = ZipDecoder().decodeBytes(cbzBytes);
        expect(decodedArchive.files.map((file) => file.name).toList(), <String>[
          'card.jpg',
        ]);

        final savedCbz = await extrasService.exportExtrasCbzToDoujinshiDir(
          'RJ01234567',
        );
        expect(await savedCbz.exists(), isTrue);
        expect(savedCbz.path.endsWith('.cbz'), isTrue);

        // Pre-read byte quota in buildExtrasCbzBytes (M7).
        final cappedExtras = ExtrasService(
          asmrDirectory: asmrDir,
          doujinshiDirectory: doujinshiDir,
          database: db,
          maxSingleExtraBytes: 4,
        );
        await expectLater(
          cappedExtras.buildExtrasCbzBytes('RJ01234567'),
          throwsA(isA<ValidationError>()),
        );
      },
    );

    test('honors preferLossless, transcodeWavToFlac, and defaultLrcMode settings (L3)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      db.settings.setMany(const <String, String>{
        'preferLossless': 'false',
        'transcodeWavToFlac': 'false',
        'defaultLrcMode': 'en-only',
      });

      final sourceDir = Directory(path.join(tempDir.path, 'source_prefs'));
      await Directory(path.join(sourceDir.path, 'wav')).create(recursive: true);
      await Directory(path.join(sourceDir.path, 'mp3')).create(recursive: true);
      await File(path.join(sourceDir.path, 'wav', '01_track.wav'))
          .writeAsBytes(<int>[1, 2]);
      await File(path.join(sourceDir.path, 'mp3', '01_track.mp3'))
          .writeAsBytes(<int>[3, 4]);

      final invokedCommands = <String>[];
      String? submittedLrcMode;
      final processor = AudioProcessor(
        commandRunner: (executable, arguments) async {
          invokedCommands.add('$executable ${arguments.join(' ')}');
          if (executable == 'ffmpeg') {
            await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
          }
          return ProcessResult(0, 0, '', '');
        },
      );
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(
        baseUrl: 'http://keigosub.local:8080',
        apiKey: 'ks-key',
        httpClient: MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          submittedLrcMode = body['lrc_mode'] as String?;
          return http.Response(
            jsonEncode(const <String, Object?>{'status': 'queued'}),
            202,
          );
        }),
      );
      addTearDown(keigoSubClient.close);

      final importer = AsmrImporter(
        asmrDirectory: Directory(path.join(tempDir.path, 'asmr_prefs')),
        database: db,
        audioProcessor: processor,
        jellyfinNotifier: jellyfinNotifier,
        keigoSubClient: keigoSubClient,
      );
      final result = await importer.importWork(
        AsmrImportRequest(
          providerId: 'retail',
          externalId: 'RJ11111111',
          workCode: 'RJ11111111',
          title: 'Prefs Work',
          sourceDirectory: sourceDir,
        ),
      );
      expect(result.workRecord.trackCount, 2);
      expect(
        await File(path.join(result.targetDirectory.path, '01_track.wav'))
            .exists(),
        isTrue,
      );
      expect(
        await File(path.join(result.targetDirectory.path, '01_track.mp3'))
            .exists(),
        isTrue,
      );
      expect(
        invokedCommands.any((cmd) => cmd.contains('-compression_level 8')),
        isFalse,
      );
      expect(submittedLrcMode, 'en-only');
    });
  });

  group('JobWorker byte budget, polling bounds, matching, and redaction (H5/M6)', () {
    test('aligns byte limits and enforces cancellation, poll cap, matching, and redaction', () async {
      expect(JobWorker.defaultMaxDownloadBytes, 256 * 1024 * 1024);
      expect(
        RunnerRpcClient.defaultMaxResponseBytes,
        greaterThanOrEqualTo(((256 * 1024 * 1024 + 2) ~/ 3) * 4 + 65536),
      );

      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final redactor = SecretRedactor(<String>['super-secret-token-999']);
      final logs = <String>[];
      final logger = Logger('test.worker')
        ..onRecord.listen((record) => logs.add(record.message));
      final webhooks = <String>[];
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: 'http://webhook.local/hook',
        webhookSecret: 'webhook-hmac-secret',
        instanceId: 'phonarr',
        httpClient: MockClient((http.Request request) async {
          webhooks.add(request.body);
          return http.Response('ok', 200);
        }),
      );
      addTearDown(webhookDispatcher.close);

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);

      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);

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

      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: Directory(path.join(tempDir.path, 'data')),
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'cookies')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: redactor,
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        sabnzbdClient: sabClient,
        downloadPollDelay: Duration.zero,
        maxPollAttempts: 2,
        redactor: redactor,
        logger: logger,
      );

      // Cancelled request exits early without polling SABnzbd.
      final now = DateTime.now().toUtc().toIso8601String();
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_cancelled',
          providerId: 'retail',
          externalId: 'RJ123456',
          title: 'Cancelled',
          requestedBy: 'tester',
          status: 'cancelled',
          progressPercent: 10,
          stage: 'cancelled',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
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

      // Recorded downloadId requires exact match (must NOT match wrong-id by name)
      // and stops after maxPollAttempts = 2.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_poll_cap',
          providerId: 'retail',
          externalId: 'RJ123456',
          title: 'Poll Cap',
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
      expect(db.requests.findById('req_poll_cap')!.status, 'failed');

      // Secret redaction on failing poll without downloadId (word-boundary match).
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_redact',
          providerId: 'retail',
          externalId: 'RJ123456',
          title: 'Redact',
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
        payload: const <String, Object?>{
          'remoteRequestId': 'req_redact',
          'request': <String, Object?>{
            'externalId': 'RJ123456',
            'title': 'Redact',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        maxAttempts: 1,
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await worker.processNextAvailable(), isTrue);
      final failedRequest = db.requests.findById('req_redact')!;
      expect(failedRequest.status, 'failed');
      expect(failedRequest.error, contains('SABnzbd download failed'));
      expect(failedRequest.error, isNot(contains('super-secret-token-999')));
      expect(failedRequest.error, contains('[REDACTED]'));
      expect(logs.join('\n'), isNot(contains('super-secret-token-999')));
      expect(webhooks.join('\n'), isNot(contains('super-secret-token-999')));

      // Short externalId (< 6 chars) must never match by substring.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_short_id',
          providerId: 'retail',
          externalId: 'RJ123',
          title: 'Short Id',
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
      expect(db.requests.findById('req_short_id')!.status, 'downloading');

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
      final boundaryWorker = JobWorker(
        database: db,
        dataDirectory: Directory(path.join(tempDir.path, 'data')),
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'cookies')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: redactor,
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        sabnzbdClient: boundarySab,
        downloadPollDelay: Duration.zero,
        maxPollAttempts: 2,
        redactor: redactor,
        logger: logger,
      );
      db.jobs.cancelForRequest('req_short_id');
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_boundary',
          providerId: 'retail',
          externalId: 'RJ123456',
          title: 'Boundary',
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
      expect(db.requests.findById('req_boundary')!.status, 'downloading');
    });

    test('matches Prowlarr grabs in SABnzbd/qBittorrent without putting guid in downloadId (H1)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'h1_data'));
      final sabCompletedDir = Directory(
        path.join(dataDir.path, 'sab', 'work_bj'),
      );
      final qbCompletedDir = Directory(
        path.join(dataDir.path, 'qb', 'exact_title'),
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'h1_ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'h1_cookies')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'h1_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        prowlarrClient: prowlarrClient,
        sabnzbdClient: sabClient,
        qbittorrentClient: qbClient,
        downloadPollDelay: Duration.zero,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      // Case 1: Match SABnzbd by work code extracted from releaseTitle.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_h1_sab',
          providerId: 'retail',
          externalId: 'short',
          title: '  [BJ01234567] Sample Voicework  ',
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
          'remoteRequestId': 'req_h1_sab',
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
      expect(db.requests.findById('req_h1_sab')!.downloadId, isNull);
      final sabPollJob = db.jobs.listRecent().firstWhere(
        (job) => job.jobType == 'poll_download',
      );
      expect(sabPollJob.payload.containsKey('downloadId'), isFalse);
      expect(sabPollJob.payload['prowlarrGuid'], 'prowlarr-indexer-guid-abc');
      expect(
        sabPollJob.payload['releaseTitle'],
        '  [BJ01234567] Sample Voicework  ',
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_h1_sab')!.status, 'completed');

      // Case 2: Match qBittorrent by normalized releaseTitle.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_h1_qb',
          providerId: 'retail',
          externalId: 'id2',
          title: '  EXACT TITLE RELEASE ',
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
          'remoteRequestId': 'req_h1_qb',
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
      expect(db.requests.findById('req_h1_qb')!.status, 'completed');
    });

    test('re-stages extension on runner 404 and enforces plan entry/byte caps (M1/M2)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final extDir = Directory(path.join(tempDir.path, 'm12_ext'));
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((http.Request request) async {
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
          if (request.url.path == '/rpc/v1/media/fetch') {
            fetchCalls += 1;
            return http.Response(
              jsonEncode(<String, Object?>{
                'base64Bytes': base64Encode(List<int>.filled(6, 7)),
                'contentType': 'audio/mpeg',
                'sizeBytes': 6,
              }),
              200,
            );
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final extService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: Directory(path.join(tempDir.path, 'm12_data')),
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'm12_cookies')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'm12_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        maxPlanEntries: 2,
        maxTotalDownloadBytes: 10,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      // Triggers runner 404 -> re-stage (stageCount = 2) -> entry cap failure.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_entry_cap',
          providerId: 'ext-audio',
          externalId: 'w1',
          title: 'Too Many Files',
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
          'remoteRequestId': 'req_entry_cap',
          'request': <String, Object?>{
            'providerId': 'ext-audio',
            'externalId': 'w1',
            'title': 'Too Many Files',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(stageCount, 2);
      expect(fetchCalls, 0);
      final entryCapReq = db.requests.findById('req_entry_cap')!;
      expect(entryCapReq.status, 'failed');
      expect(entryCapReq.error, contains('maximum entry count'));

      // Cumulative total byte cap: 2 files x 6 bytes = 12 > 10 bytes.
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
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_byte_cap',
          providerId: 'ext-audio',
          externalId: 'w2',
          title: 'Too Many Bytes',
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
          'remoteRequestId': 'req_byte_cap',
          'request': <String, Object?>{
            'providerId': 'ext-audio',
            'externalId': 'w2',
            'title': 'Too Many Bytes',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(fetchCalls, 2);
      final byteCapReq = db.requests.findById('req_byte_cap')!;
      expect(byteCapReq.status, 'failed');
      expect(byteCapReq.error, contains('maximum total download size'));
    });

    test('recovers interrupted running jobs on JobWorker.start and guards in-flight cancellation (M3/L2)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);

      // Seed two jobs left in running state: one retryable, one exhausted.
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'l2_ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);

      final webhookStatuses = <String>[];
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: 'http://webhook.local/hook',
        webhookSecret: 'secret',
        instanceId: 'phonarr',
        httpClient: MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final status = body['status'] as String;
          webhookStatuses.add(status);
          if (status == 'importing') {
            // Simulate user cancelling request right before importWork runs.
            db.requests.updateProgress(
              remoteRequestId: body['remoteRequestId'] as String,
              status: 'cancelled',
              progressPercent: 80,
              stage: 'cancelled',
              message: 'Cancelled mid-flight.',
            );
          }
          return http.Response('ok', 200);
        }),
      );
      addTearDown(webhookDispatcher.close);

      final dataDir = Directory(path.join(tempDir.path, 'l2_data'));
      final sourceDir = Directory(path.join(dataDir.path, 'src'));
      await sourceDir.create(recursive: true);
      await File(path.join(sourceDir.path, '01.mp3'))
          .writeAsBytes(<int>[1, 2, 3]);

      final sabClient = SabnzbdClient(
        baseUrl: 'http://sab.local:8080',
        apiKey: 'sab-key',
        httpClient: MockClient((_) async {
          // Cancel request in-flight right before SABnzbd reports failure.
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

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'l2_cookies')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'l2_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        sabnzbdClient: sabClient,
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

      final now = DateTime.now().toUtc().toIso8601String();
      // L2 case 1: cancelled while transitioning to importing -> import skipped, no completed webhook.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_cancel_import',
          providerId: 'retail',
          externalId: 'RJ888888',
          title: 'Cancel Import',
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
        jobType: 'import_directory',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancel_import',
          'sourcePath': 'src',
          'request': <String, Object?>{
            'externalId': 'RJ888888',
            'title': 'Cancel Import',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_cancel_import')!.status, 'cancelled');
      expect(db.works.findByExternalId('RJ888888'), isNull);
      expect(webhookStatuses, <String>['importing']);

      // L2 case 2: cancelled during failing poll -> stays cancelled, no failed webhook.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_cancel_fail',
          providerId: 'retail',
          externalId: 'RJ777777',
          title: 'Cancel Fail',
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
        payload: const <String, Object?>{
          'remoteRequestId': 'req_cancel_fail',
          'request': <String, Object?>{
            'externalId': 'RJ777777',
            'title': 'Cancel Fail',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        maxAttempts: 1,
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_cancel_fail')!.status, 'cancelled');
      expect(webhookStatuses, isNot(contains('failed')));
    });

    test('PhonarrApp retains and closes Prowlarr, SABnzbd, and qBittorrent clients (M3)', () async {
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

    test('extracts completed qBittorrent single-file zip and zip directory without modifying seeding files (M1)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'm1_zip_data'));
      final qbDir = Directory(path.join(dataDir.path, 'qb'));
      final zippedFolder = Directory(path.join(qbDir.path, 'dir_release'));
      await zippedFolder.create(recursive: true);

      final singleZipArchive = Archive()
        ..addFile(ArchiveFile.bytes('01_single.mp3', <int>[1, 2, 3, 4]));
      final singleZipBytes = ZipEncoder().encode(singleZipArchive);
      final singleZipFile = File(path.join(qbDir.path, 'single_release.zip'));
      await singleZipFile.writeAsBytes(singleZipBytes);

      final dirZipArchive = Archive()
        ..addFile(ArchiveFile.bytes('01_nested.mp3', <int>[5, 6, 7, 8]));
      final dirZipBytes = ZipEncoder().encode(dirZipArchive);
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'm1_zip_ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'm1_zip_ck')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'm1_zip_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(<int>[1, 2, 3]);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        qbittorrentClient: qbClient,
        downloadPollDelay: Duration.zero,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      for (final entry in const <(String, String, String, String)>[
        ('req_single_zip', 'RJ900001', 'Single Zip', 'hash-single-zip'),
        ('req_dir_zip', 'RJ900002', 'Dir Zip', 'hash-dir-zip'),
        ('req_missing_zip', 'RJ900003', 'Missing Path', 'hash-missing'),
      ]) {
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: entry.$1,
            providerId: 'retail',
            externalId: entry.$2,
            title: entry.$3,
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            downloadId: entry.$4,
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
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
          nextRunAt: DateTime.now().toUtc().subtract(
            const Duration(seconds: 1),
          ),
        );
      }

      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);

      expect(db.requests.findById('req_single_zip')!.status, 'completed');
      expect(db.requests.findById('req_dir_zip')!.status, 'completed');
      expect(db.requests.findById('req_missing_zip')!.status, 'failed');
      expect(db.works.findByExternalId('RJ900001')!.trackCount, 1);
      expect(db.works.findByExternalId('RJ900002')!.trackCount, 1);

      // Seeding archives must remain intact and temp extraction dirs cleaned up.
      expect(await singleZipFile.exists(), isTrue);
      expect(await singleZipFile.readAsBytes(), singleZipBytes);
      expect(await dirZipFile.exists(), isTrue);
      expect(await dirZipFile.readAsBytes(), dirZipBytes);
      expect(
        await Directory(
          path.join(dataDir.path, '.downloads', 'req_single_zip-extract'),
        ).exists(),
        isFalse,
      );
      expect(
        await Directory(
          path.join(dataDir.path, '.downloads', 'req_dir_zip-extract'),
        ).exists(),
        isFalse,
      );

      // Symlinked download path must be rejected cleanly.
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
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_symlink',
            providerId: 'retail',
            externalId: 'RJ900004',
            title: 'Symlink Zip',
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            downloadId: 'hash-symlink',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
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
          nextRunAt: DateTime.now().toUtc().subtract(
            const Duration(seconds: 1),
          ),
        );
        expect(await worker.processNextAvailable(), isTrue);
        final symlinkReq = db.requests.findById('req_symlink')!;
        expect(symlinkReq.status, 'failed');
        expect(symlinkReq.error, contains('symlink'));
      }
    });

    test('caps in-flight jobs and defers downloading state until gate slot is free (M2)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'm2_cap_data'));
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'm2_cap_ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'm2_cap_ck')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'm2_cap_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async =>
                ProcessResult(0, 0, '', ''),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        prowlarrClient: prowlarrClient,
        maxConcurrentDownloads: 1,
        maxConcurrentTranscodes: 1,
        maxInFlightJobs: 1,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      for (final id in const <String>['req_cap_1', 'req_cap_2']) {
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: id,
            providerId: 'retail',
            externalId: 'RJ800001',
            title: id,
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

      // Second call must return false immediately without claiming the second job.
      expect(await worker.processNextAvailable(), isFalse);
      expect(grabCalls, 1);
      expect(db.requests.findById('req_cap_2')!.status, 'queued');
      final pendingJobs = db.jobs
          .listRecent()
          .where((job) => job.status == 'pending')
          .toList();
      expect(pendingJobs, hasLength(1));

      releaseFirstGrab.complete();
      expect(await firstRun, isTrue);

      // Once the first job completes, the second job can be claimed and run.
      expect(await worker.processNextAvailable(), isTrue);
      expect(grabCalls, 2);
      expect(db.requests.findById('req_cap_1')!.status, 'downloading');
      expect(db.requests.findById('req_cap_2')!.status, 'downloading');
    });

    test('reschedules pending poll_download in place without creating duplicate rows (L2)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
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
                'hash': 'hash-in-progress',
                'name': '[RJ700001] Downloading',
                'state': 'downloading',
                'category': 'asmr',
                'progress': 0.5,
                'content_path': 'qb/in_progress',
                'save_path': 'qb',
              },
            ]),
            200,
          );
        }),
      );
      addTearDown(qbClient.close);

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'l2_poll_ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: Directory(path.join(tempDir.path, 'l2_poll_data')),
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'l2_poll_ck')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'l2_poll_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async =>
                ProcessResult(0, 0, '', ''),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        qbittorrentClient: qbClient,
        downloadPollDelay: Duration.zero,
        maxPollAttempts: 10,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_inplace_poll',
          providerId: 'retail',
          externalId: 'RJ700001',
          title: 'In-place Poll',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 10,
          stage: 'downloading',
          downloadId: 'hash-in-progress',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final originalJob = db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_inplace_poll',
          'downloadId': 'hash-in-progress',
          'request': <String, Object?>{
            'externalId': 'RJ700001',
            'title': 'In-place Poll',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );

      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);

      final allJobs = db.jobs.listRecent();
      expect(allJobs, hasLength(1));
      expect(allJobs.single.id, originalJob.id);
      expect(allJobs.single.status, 'pending');
      expect(allJobs.single.attempts, 0);
      expect(allJobs.single.payload['pollCount'], 3);
      expect(allJobs.single.lastError, isNull);
    });

    test('preserves colliding filenames across multi-disc archives in both import and download paths (R4 M1)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'r4_multidisc_data'));
      final releaseDir = Directory(path.join(dataDir.path, 'qb', 'multidisc'));
      await releaseDir.create(recursive: true);

      final disc1Bytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('01.flac', <int>[1, 2, 3, 4])),
      );
      final disc2Bytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes('01.flac', <int>[5, 6, 7, 8])),
      );
      await File(path.join(releaseDir.path, 'Disc1.zip'))
          .writeAsBytes(disc1Bytes);
      await File(path.join(releaseDir.path, 'Disc2.zip'))
          .writeAsBytes(disc2Bytes);

      final extDir = Directory(path.join(tempDir.path, 'r4_multidisc_ext'));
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((http.Request request) async {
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
          if (request.url.path == '/rpc/v1/media/fetch') {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            final url = body['url'] as String;
            final bytes = url.endsWith('Disc1.zip') ? disc1Bytes : disc2Bytes;
            return http.Response(
              jsonEncode(<String, Object?>{
                'base64Bytes': base64Encode(bytes),
                'contentType': 'application/zip',
                'sizeBytes': bytes.length,
              }),
              200,
            );
          }
          return http.Response('unexpected', 404);
        }),
      );
      addTearDown(runnerClient.close);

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

      final extService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'r4_md_ck')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'r4_md_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async =>
                ProcessResult(0, 0, '', ''),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        qbittorrentClient: qbClient,
        downloadPollDelay: Duration.zero,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      // Path 1: _importCompletedDownload with Disc1.zip & Disc2.zip.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_r4_md_qb',
          providerId: 'retail',
          externalId: 'RJ910001',
          title: 'Multi Disc QB',
          requestedBy: 'tester',
          status: 'downloading',
          progressPercent: 50,
          stage: 'downloading',
          downloadId: 'hash-multidisc',
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      db.jobs.enqueue(
        jobType: 'poll_download',
        payload: const <String, Object?>{
          'remoteRequestId': 'req_r4_md_qb',
          'downloadId': 'hash-multidisc',
          'request': <String, Object?>{
            'externalId': 'RJ910001',
            'title': 'Multi Disc QB',
            'requestedBy': 'tester',
          },
          'pollCount': 0,
        },
        nextRunAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_r4_md_qb')!.status, 'completed');
      final qbWork = db.works.findByExternalId('RJ910001')!;
      expect(qbWork.trackCount, 2);
      final qbAudioPayloads =
          Directory(
                qbWork.relativePath.isEmpty
                    ? path.join(tempDir.path, 'r4_md_asmr')
                    : path.join(
                        tempDir.path,
                        'r4_md_asmr',
                        qbWork.relativePath,
                      ),
              )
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

      // Path 2: _extractIfArchives via fulfill_request archive plan.
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: 'req_r4_md_ext',
          providerId: 'ext-multidisc',
          externalId: 'RJ910002',
          title: 'Multi Disc Ext',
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
          'remoteRequestId': 'req_r4_md_ext',
          'request': <String, Object?>{
            'providerId': 'ext-multidisc',
            'externalId': 'RJ910002',
            'title': 'Multi Disc Ext',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      expect(db.requests.findById('req_r4_md_ext')!.status, 'completed');
      final extWork = db.works.findByExternalId('RJ910002')!;
      expect(extWork.trackCount, 2);
    });

    test('fails closed terminally on cumulative archive file/byte quota and archive count cap (R4 M1)', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'r4_quota_data'));

      final fileQuotaDir = Directory(path.join(dataDir.path, 'qb', 'files'));
      final byteQuotaDir = Directory(path.join(dataDir.path, 'qb', 'bytes'));
      final countCapDir = Directory(path.join(dataDir.path, 'qb', 'count'));
      await fileQuotaDir.create(recursive: true);
      await byteQuotaDir.create(recursive: true);
      await countCapDir.create(recursive: true);

      // Two archives each with 2 files (each fits maxFiles: 3; total 4 > 3).
      for (final name in const <String>['Disc1.zip', 'Disc2.zip']) {
        final bytes = ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile.bytes('01.mp3', <int>[1]))
            ..addFile(ArchiveFile.bytes('02.mp3', <int>[2])),
        );
        await File(path.join(fileQuotaDir.path, name)).writeAsBytes(bytes);
      }

      // Two archives each with 6 bytes (each fits maxUncompressedBytes: 10; total 12 > 10).
      for (final name in const <String>['Disc1.zip', 'Disc2.zip']) {
        final bytes = ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile.bytes('01.mp3', List<int>.filled(6, 9))),
        );
        await File(path.join(byteQuotaDir.path, name)).writeAsBytes(bytes);
      }

      // Three archives when maxArchiveCount is 2.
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'r4_q_ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      JobWorker buildWorker({
        required ArchiveQuotas quotas,
        required int maxArchives,
      }) => JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'r4_q_ck')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'r4_q_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async =>
                ProcessResult(0, 0, '', ''),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        qbittorrentClient: qbClient,
        archiveQuotas: quotas,
        maxArchiveCount: maxArchives,
        downloadPollDelay: Duration.zero,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      void enqueuePoll(String requestId, String externalId, String hash) {
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: requestId,
            providerId: 'retail',
            externalId: externalId,
            title: requestId,
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            downloadId: hash,
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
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
          nextRunAt: DateTime.now().toUtc().subtract(
            const Duration(seconds: 1),
          ),
        );
      }

      // Case 1: Cumulative file count breach.
      enqueuePoll('req_r4_file_quota', 'RJ920001', 'hash-file-quota');
      final fileWorker = buildWorker(
        quotas: const ArchiveQuotas(maxFiles: 3, maxUncompressedBytes: 1024),
        maxArchives: 10,
      );
      expect(await fileWorker.processNextAvailable(), isTrue);
      final fileReq = db.requests.findById('req_r4_file_quota')!;
      expect(fileReq.status, 'failed');
      expect(fileReq.error, contains('maximum file count'));
      final fileJob = db.jobs.listRecent().firstWhere(
        (job) => job.payload['remoteRequestId'] == 'req_r4_file_quota',
      );
      expect(fileJob.status, 'failed');
      expect(fileJob.attempts, 1);

      // Case 2: Cumulative byte quota breach.
      enqueuePoll('req_r4_byte_quota', 'RJ920002', 'hash-byte-quota');
      final byteWorker = buildWorker(
        quotas: const ArchiveQuotas(maxFiles: 10, maxUncompressedBytes: 10),
        maxArchives: 10,
      );
      expect(await byteWorker.processNextAvailable(), isTrue);
      final byteReq = db.requests.findById('req_r4_byte_quota')!;
      expect(byteReq.status, 'failed');
      expect(byteReq.error, contains('uncompressed size quota'));
      final byteJob = db.jobs.listRecent().firstWhere(
        (job) => job.payload['remoteRequestId'] == 'req_r4_byte_quota',
      );
      expect(byteJob.status, 'failed');
      expect(byteJob.attempts, 1);

      // Case 3: Maximum archive count cap.
      enqueuePoll('req_r4_count_cap', 'RJ920003', 'hash-count-cap');
      final countWorker = buildWorker(
        quotas: const ArchiveQuotas(maxFiles: 100, maxUncompressedBytes: 1024),
        maxArchives: 2,
      );
      expect(await countWorker.processNextAvailable(), isTrue);
      final countReq = db.requests.findById('req_r4_count_cap')!;
      expect(countReq.status, 'failed');
      expect(countReq.error, contains('maximum archive count'));
      final countJob = db.jobs.listRecent().firstWhere(
        (job) => job.payload['remoteRequestId'] == 'req_r4_count_cap',
      );
      expect(countJob.status, 'failed');
      expect(countJob.attempts, 1);
    });

    test('rejects symlinked download paths inside DATA_DIR when RemotePathMapper is configured (R4 L1)', () async {
      final dataDir = Directory(path.join(tempDir.path, 'r4_sym_data'));
      final qbDir = Directory(path.join(dataDir.path, 'qb'));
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

      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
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
        allowedLocalRoot: dataDir,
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

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8091',
        token: 'runner-token',
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(runnerClient.close);
      final extService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'r4_sym_ext')),
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extService.close);
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(webhookDispatcher.close);

      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: extService,
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'r4_sym_ck')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'r4_sym_asmr')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async =>
                ProcessResult(0, 0, '', ''),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
        qbittorrentClient: qbClient,
        remotePathMapper: mapper,
        downloadPollDelay: Duration.zero,
      );

      final now = DateTime.now().toUtc().toIso8601String();
      for (final entry in const <(String, String, String)>[
        ('req_r4_sym_file', 'RJ930001', 'hash-sym-file'),
        ('req_r4_sym_dir', 'RJ930002', 'hash-sym-dir'),
      ]) {
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: entry.$1,
            providerId: 'retail',
            externalId: entry.$2,
            title: entry.$1,
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            downloadId: entry.$3,
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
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
          nextRunAt: DateTime.now().toUtc().subtract(
            const Duration(seconds: 1),
          ),
        );
      }

      expect(await worker.processNextAvailable(), isTrue);
      expect(await worker.processNextAvailable(), isTrue);

      for (final requestId in const <String>[
        'req_r4_sym_file',
        'req_r4_sym_dir',
      ]) {
        final requestRecord = db.requests.findById(requestId)!;
        expect(requestRecord.status, 'failed');
        expect(requestRecord.error, contains('symlink'));
        final jobRecord = db.jobs.listRecent().firstWhere(
          (job) => job.payload['remoteRequestId'] == requestId,
        );
        expect(jobRecord.status, 'failed');
        expect(jobRecord.attempts, 1);
      }
    });

    test('terminal auth/conflict errors fail immediately, cancelled requests are not completed, and cleanupAbandonedStaging preserves active requests', () async {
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

      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final now = DateTime.now().toUtc().toIso8601String();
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
            remoteRequestId: 'req_cancelled',
            providerId: 'local',
            externalId: 'CANCEL-1',
            title: 'Cancelled',
            requestedBy: 'tester',
            status: 'cancelled',
            progressPercent: 0,
            stage: 'cancelled',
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
      final jellyfinNotifier = JellyfinNotifier(
        baseUrl: null,
        apiKey: null,
        libraryId: null,
      );
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      final webhookDispatcher = WebhookDispatcher(
        webhookUrl: null,
        webhookSecret: null,
        instanceId: 'phonarr',
      );
      addTearDown(() {
        jellyfinNotifier.dispose();
        keigoSubClient.close();
        webhookDispatcher.close();
      });
      final worker = JobWorker(
        database: db,
        dataDirectory: dataDir,
        extensionService: ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_term')),
          runnerClient: runnerClient,
        ),
        runnerClient: runnerClient,
        providerSession: ProviderSession(
          cookiesDirectory: Directory(path.join(tempDir.path, 'ck_term')),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
          secretRedactor: SecretRedactor(),
        ),
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'asmr_term')),
          database: db,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async =>
                ProcessResult(0, 0, '', ''),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        ),
        webhookDispatcher: webhookDispatcher,
      );

      final removed = await worker.cleanupAbandonedStaging();
      expect(removed, 2);
      expect(await activeDir.exists(), isTrue);
      expect(await staleDir.exists(), isFalse);
      expect(await staleExtractDir.exists(), isFalse);

      final cancelledJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 3,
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
      expect(await worker.processNextAvailable(), isTrue);
      final updatedCancelled = db.jobs.listRecent().firstWhere(
        (j) => j.id == cancelledJob.id,
      );
      expect(updatedCancelled.status, isNot('completed'));

      final providersDir = await Directory.systemTemp.createTemp(
        'phonarr_term_prov_',
      );
      addTearDown(() async {
        ProviderExtension.setDirectoryOverride(null);
        await providersDir.delete(recursive: true);
      });
      await File.fromUri(
        providersDir.uri.resolve('retail.provider.json'),
      ).writeAsString(
        '{"apps":["phonarr"],"name":"Retail","runtime":"python",'
        '"transport":"library","cookieDomain":"example.org",'
        '"receiveSession":true,"sessionProtocol":"verified-v1",'
        '"hosts":["example.org"],"capabilities":["verifySession","purchases"]}',
      );
      await File.fromUri(providersDir.uri.resolve('retail.py'))
          .writeAsString('');
      ProviderExtension.setDirectoryOverride(providersDir);

      final unauthJob = db.jobs.enqueue(
        jobType: 'fulfill_request',
        maxAttempts: 3,
        payload: const <String, Object?>{
          'remoteRequestId': 'req_unauth',
          'request': <String, Object?>{
            'providerId': 'retail',
            'externalId': 'UNAUTH-1',
            'title': 'Unauth',
            'requestedBy': 'tester',
          },
        },
      );
      expect(await worker.processNextAvailable(), isTrue);
      final updatedUnauth = db.jobs.listRecent().firstWhere(
        (j) => j.id == unauthJob.id,
      );
      expect(updatedUnauth.status, 'failed');
      expect(updatedUnauth.attempts, 1);
      expect(db.requests.findById('req_unauth')!.status, 'failed');
    });
  });
}
