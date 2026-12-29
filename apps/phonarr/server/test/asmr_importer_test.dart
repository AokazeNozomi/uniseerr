import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:phonarr/phonarr.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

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
    tempDir = await createPackageTestTempDir('phonarr_pipeline_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('AsmrImporter, LibraryPromotionService & ExtrasService', () {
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
          audioProcessor: processor,
        );
        final promotionService = LibraryPromotionService(
          database: db,
          asmrImporter: importer,
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        );

        final result = await promotionService.importWork(
          AsmrImportRequest(
            providerId: 'extension',
            externalId: 'RJ01234567',
            workCode: 'RJ01234567',
            title: 'Starlight Whisper',
            circle: 'Quiet Circle',
            voiceActors: const <String>['Alice'],
            sourceDirectory: sourceDir,
            requestTranslation: true,
          ),
        );

        expect(result.workRecord.trackCount, 1);
        expect(result.workRecord.audioFormat, 'FLAC');
        expect(result.workRecord.hasScripts, isTrue);
        expect(result.workRecord.hasExtras, isTrue);
        expect(result.workRecord.extrasCount, 3);
        expect(result.workRecord.subtitlesStatus, 'error');
        expect(result.workRecord.subtitlesError, isNotNull);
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
          sandboxAssetContentSecurityPolicy,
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

        // Pre-read byte quota in buildExtrasCbzBytes.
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

    test(
      'honors preferLossless, transcodeWavToFlac, and defaultLrcMode settings',
      () async {
        final db = PhonarrDatabase.inMemory();
        addTearDown(db.close);
        db.settings.setMany(const <String, String>{
          'preferLossless': 'false',
          'transcodeWavToFlac': 'false',
          'defaultLrcMode': 'en-only',
        });

        final sourceDir = Directory(path.join(tempDir.path, 'source_prefs'));
        await Directory(path.join(sourceDir.path, 'wav'))
            .create(recursive: true);
        await Directory(path.join(sourceDir.path, 'mp3'))
            .create(recursive: true);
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

        final promotionService = LibraryPromotionService(
          database: db,
          asmrImporter: AsmrImporter(
            asmrDirectory: Directory(path.join(tempDir.path, 'asmr_prefs')),
            audioProcessor: processor,
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        );
        final result = await promotionService.importWork(
          AsmrImportRequest(
            providerId: 'extension',
            externalId: 'RJ11111111',
            workCode: 'RJ11111111',
            title: 'Prefs Work',
            sourceDirectory: sourceDir,
            requestTranslation: true,
          ),
        );
        expect(result.workRecord.trackCount, 2);
        expect(result.workRecord.audioFormat, 'MIXED');
        expect(result.workRecord.subtitlesStatus, 'queued');
        expect(result.workRecord.lrcMode, 'en-only');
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
      },
    );

    test('defaults unset lrcMode to bilingual, normalizes en to en-only, and rejects invalid values', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);

      final sourceDir = Directory(path.join(tempDir.path, 'source_lrc'));
      await sourceDir.create(recursive: true);
      await File(path.join(sourceDir.path, '01_track.flac'))
          .writeAsBytes(<int>[1, 2, 3]);

      final submittedModes = <String?>[];
      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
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

      final promotionService = LibraryPromotionService(
        database: db,
        asmrImporter: AsmrImporter(
          asmrDirectory: Directory(path.join(tempDir.path, 'asmr_lrc')),
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(_jpegBytes);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
        ),
        jellyfinNotifier: jellyfinNotifier,
        keigoSubClient: keigoSubClient,
      );

      await promotionService.importWork(
        AsmrImportRequest(
          providerId: 'extension',
          externalId: 'RJ22222222',
          workCode: 'RJ22222222',
          title: 'Default Mode Work',
          sourceDirectory: sourceDir,
          requestTranslation: true,
        ),
      );
      await promotionService.importWork(
        AsmrImportRequest(
          providerId: 'extension',
          externalId: 'RJ33333333',
          workCode: 'RJ33333333',
          title: 'Normalized Mode Work',
          sourceDirectory: sourceDir,
          lrcMode: ' EN ',
          requestTranslation: true,
        ),
      );
      expect(submittedModes, <String?>['bilingual', 'en-only']);

      await expectLater(
        promotionService.importWork(
          AsmrImportRequest(
            providerId: 'extension',
            externalId: 'RJ44444444',
            workCode: 'RJ44444444',
            title: 'Invalid Mode Work',
            sourceDirectory: sourceDir,
            lrcMode: 'jp-only',
          ),
        ),
        throwsA(isA<ValidationError>()),
      );
    });

    test(
      'scanLibrary deduplicates extension-imported works by relative_path',
      () async {
        final db = PhonarrDatabase.inMemory();
        addTearDown(db.close);
        final asmrDir = Directory(path.join(tempDir.path, 'asmr_dedup'));
        final sourceDir = Directory(path.join(tempDir.path, 'src_dedup'));
        await sourceDir.create(recursive: true);
        await File(path.join(sourceDir.path, '01_track.flac'))
            .writeAsBytes(<int>[1, 2, 3]);

        final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
        addTearDown(jellyfinNotifier.dispose);
        final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
        addTearDown(keigoSubClient.close);

        final promotionService = LibraryPromotionService(
          database: db,
          asmrImporter: AsmrImporter(
            asmrDirectory: asmrDir,
            audioProcessor: AudioProcessor(
              commandRunner: (executable, arguments) async {
                if (executable == 'ffmpeg') {
                  await File(arguments.last).writeAsBytes(_jpegBytes);
                }
                return ProcessResult(0, 0, '', '');
              },
            ),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        );

        final imported = await promotionService.importWork(
          AsmrImportRequest(
            providerId: 'audio-ext',
            externalId: 'custom-provider-slug-42',
            title: 'Evening Rain',
            circle: 'Rain Circle',
            sourceDirectory: sourceDir,
          ),
        );
        expect(imported.workRecord.externalId, 'custom-provider-slug-42');
        expect(imported.workRecord.providerId, 'audio-ext');

        final scannedCount = await promotionService.scanLibrary();
        expect(scannedCount, 1);

        final allWorks = db.works.list();
        expect(allWorks, hasLength(1));
        expect(allWorks.single.providerId, 'audio-ext');
        expect(allWorks.single.externalId, 'custom-provider-slug-42');
        expect(allWorks.single.circle, 'Rain Circle');
        expect(allWorks.single.trackCount, 1);
      },
    );

    test('disambiguates colliding folder and CBZ names across providers and requires a real file in _scripts/', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final asmrDir = Directory(path.join(tempDir.path, 'asmr_collision'));
      final doujinshiDir = Directory(
        path.join(tempDir.path, 'doujinshi_collision'),
      );
      final sourceA = Directory(path.join(tempDir.path, 'src_collision_a'));
      final sourceB = Directory(path.join(tempDir.path, 'src_collision_b'));
      await Directory(path.join(sourceA.path, 'bonus')).create(recursive: true);
      await Directory(path.join(sourceB.path, 'bonus')).create(recursive: true);
      await File(path.join(sourceA.path, '01.flac'))
          .writeAsBytes(<int>[1, 2, 3]);
      await File(path.join(sourceA.path, 'bonus', 'card.jpg'))
          .writeAsBytes(_jpegBytes);
      await File(path.join(sourceB.path, '01.flac'))
          .writeAsBytes(<int>[4, 5, 6]);
      await File(path.join(sourceB.path, 'bonus', 'card.jpg'))
          .writeAsBytes(_jpegBytes);

      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);

      final promotionService = LibraryPromotionService(
        database: db,
        asmrImporter: AsmrImporter(
          asmrDirectory: asmrDir,
          audioProcessor: AudioProcessor(
            commandRunner: (executable, arguments) async {
              if (executable == 'ffmpeg') {
                await File(arguments.last).writeAsBytes(_jpegBytes);
              }
              return ProcessResult(0, 0, '', '');
            },
          ),
        ),
        jellyfinNotifier: jellyfinNotifier,
        keigoSubClient: keigoSubClient,
      );

      final first = await promotionService.importWork(
        AsmrImportRequest(
          providerId: 'ext-alpha',
          externalId: 'alpha-1',
          title: 'Shared:Title',
          sourceDirectory: sourceA,
        ),
      );
      final second = await promotionService.importWork(
        AsmrImportRequest(
          providerId: 'ext-beta',
          externalId: 'beta-1',
          title: 'Shared/Title',
          sourceDirectory: sourceB,
        ),
      );

      expect(
        first.workRecord.relativePath,
        isNot(equals(second.workRecord.relativePath)),
      );
      expect(await first.targetDirectory.exists(), isTrue);
      expect(await second.targetDirectory.exists(), isTrue);

      // Empty _scripts/ directory must report hasScripts = false on scan.
      await Directory(path.join(first.targetDirectory.path, '_scripts'))
          .create(recursive: true);
      expect(await promotionService.scanLibrary(), 2);
      final firstAfterScan = db.works.findByExternalId('alpha-1')!;
      expect(firstAfterScan.hasScripts, isFalse);

      // Colliding sanitized CBZ names must export to distinct files.
      final extrasService = ExtrasService(
        asmrDirectory: asmrDir,
        doujinshiDirectory: doujinshiDir,
        database: db,
      );
      final cbzA = await extrasService.exportExtrasCbzToDoujinshiDir('alpha-1');
      final cbzB = await extrasService.exportExtrasCbzToDoujinshiDir('beta-1');
      expect(cbzA.path, isNot(equals(cbzB.path)));
      expect(await cbzA.exists(), isTrue);
      expect(await cbzB.exists(), isTrue);
    });

    test(
      'scanLibrary succeeds when two providers share an external_id',
      () async {
        final db = PhonarrDatabase.inMemory();
        addTearDown(db.close);
        final asmrDir = Directory(
          path.join(tempDir.path, 'asmr_shared_ext_id'),
        );
        final folder = Directory(path.join(asmrDir.path, 'shared-work'));
        await folder.create(recursive: true);
        await File(path.join(folder.path, '01.flac')).writeAsBytes(<int>[1, 2]);

        final now = formatSqliteUtcTimestamp(DateTime.utc(2026, 12, 1));
        for (final provider in const <String>['ext-a', 'ext-b']) {
          db.works.upsert(
            AsmrWorkRecord(
              externalId: 'shared-work',
              providerId: provider,
              title: 'Work $provider',
              voiceActors: const <String>[],
              tags: const <String>[],
              isAdult: false,
              relativePath: 'work-$provider',
              trackCount: 1,
              hasScripts: false,
              hasExtras: false,
              extrasCount: 0,
              updatedAt: now,
            ),
          );
        }

        final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
        addTearDown(jellyfinNotifier.dispose);
        final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
        addTearDown(keigoSubClient.close);

        final promotionService = LibraryPromotionService(
          database: db,
          asmrImporter: AsmrImporter(
            asmrDirectory: asmrDir,
            audioProcessor: AudioProcessor(
              commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
            ),
          ),
          jellyfinNotifier: jellyfinNotifier,
          keigoSubClient: keigoSubClient,
        );

        expect(await promotionService.scanLibrary(), 1);
        expect(db.works.list(), hasLength(3));
      },
    );

    test('concurrent importWork calls with colliding sanitized folder names preserve both directories', () async {
      final db = PhonarrDatabase.inMemory();
      addTearDown(db.close);
      final asmrDir = Directory(path.join(tempDir.path, 'asmr_concurrent'));
      final sourceA = Directory(path.join(tempDir.path, 'src_concurrent_a'));
      final sourceB = Directory(path.join(tempDir.path, 'src_concurrent_b'));
      await sourceA.create(recursive: true);
      await sourceB.create(recursive: true);
      await File(path.join(sourceA.path, '01_a.flac'))
          .writeAsBytes(<int>[1, 2, 3]);
      await File(path.join(sourceB.path, '01_b.flac'))
          .writeAsBytes(<int>[4, 5, 6]);

      final jellyfinNotifier = JellyfinNotifier(baseUrl: null, apiKey: null);
      addTearDown(jellyfinNotifier.dispose);
      final keigoSubClient = KeigoSubClient(baseUrl: null, apiKey: null);
      addTearDown(keigoSubClient.close);

      final promotionService = LibraryPromotionService(
        database: db,
        asmrImporter: AsmrImporter(
          asmrDirectory: asmrDir,
          audioProcessor: AudioProcessor(
            commandRunner: (_, _) async => ProcessResult(0, 0, '', ''),
          ),
        ),
        jellyfinNotifier: jellyfinNotifier,
        keigoSubClient: keigoSubClient,
      );

      Future<AsmrImportResult>? secondFuture;
      final first = await promotionService.importWork(
        AsmrImportRequest(
          providerId: 'ext-alpha',
          externalId: 'alpha-c1',
          title: 'Concurrent:Title',
          sourceDirectory: sourceA,
          beforePublish: () {
            secondFuture = promotionService.importWork(
              AsmrImportRequest(
                providerId: 'ext-beta',
                externalId: 'beta-c1',
                title: 'Concurrent/Title',
                sourceDirectory: sourceB,
              ),
            );
          },
        ),
      );
      final second = await secondFuture!;

      expect(
        first.workRecord.relativePath,
        isNot(equals(second.workRecord.relativePath)),
      );
      expect(
        await File(path.join(first.targetDirectory.path, '01_a.flac')).exists(),
        isTrue,
      );
      expect(
        await File(path.join(second.targetDirectory.path, '01_b.flac'))
            .exists(),
        isTrue,
      );
      final persisted = db.works.list();
      expect(persisted, hasLength(2));
      expect(
        persisted.map((work) => work.relativePath).toSet(),
        equals(<String>{
          first.workRecord.relativePath,
          second.workRecord.relativePath,
        }),
      );
    });
  });
}
