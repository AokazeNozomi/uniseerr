import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr/inkarr.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:xml/xml.dart';

import 'packaging_test_fixtures.dart';
import 'test_support.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('inkarr_cbz_test_');
  });

  group('ComicInfoBuilder & streaming CBZ injection', () {
    test('escapes XML special characters and sets Manga/AgeRating/Notes', () {
      final xml = ComicInfoBuilder.buildXml(
        const ComicInfoMetadata(
          title: 'Tom & Jerry <Vol. 1> "Special"',
          series: "Creator's Anthology",
          summary: 'A & B < C\x00clean',
          writers: <String>['Alice & Co'],
          pencillers: <String>['Bob <Artist>'],
          tags: <String>['comedy', 'slice of life'],
          languageIso: 'ja',
          pageCount: 24,
          web: 'https://anilist.co/manga/12345',
          isManga: true,
          isAdult: true,
          canonicalIds: <String, String>{
            'anilist': '12345',
            'local': 'RJ01234567',
          },
        ),
      );
      final parsedDoc = XmlDocument.parse(xml);
      final root = parsedDoc.rootElement;
      expect(
        root.getElement('Title')!.innerText,
        'Tom & Jerry <Vol. 1> "Special"',
      );
      expect(root.getElement('Series')!.innerText, "Creator's Anthology");
      expect(root.getElement('Summary')!.innerText, 'A & B < Cclean');
      expect(root.getElement('Manga')!.innerText, 'Yes');
      expect(root.getElement('AgeRating')!.innerText, 'Adults Only 18+');
      expect(root.getElement('Notes')!.innerText, contains('AniList:12345'));
      expect(root.getElement('Notes')!.innerText, contains('local:RJ01234567'));
      expect(root.getElement('PageCount')!.innerText, '24');
    });

    test(
      'injectComicInfoIntoCbz replaces existing ComicInfo.xml atomically',
      () async {
        final cbzFile = File(path.join(tempDir.path, 'sample.cbz'));
        final archive = Archive()
          ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
          ..addFile(ArchiveFile.bytes('0002.png', pngBytes))
          ..addFile(
            ArchiveFile.string(
              'ComicInfo.xml',
              '<ComicInfo><Title>Old Title</Title></ComicInfo>',
            ),
          );
        await cbzFile.writeAsBytes(ZipEncoder().encodeBytes(archive));

        await injectComicInfoIntoCbz(
          cbzFile,
          const ComicInfoMetadata(
            title: 'New Title',
            series: 'New Series',
            pageCount: 2,
            isManga: true,
            isAdult: false,
            canonicalIds: <String, String>{'anilist': '999'},
          ),
        );

        final decoded = ZipDecoder().decodeBytes(await cbzFile.readAsBytes());
        final names = decoded.files.map((file) => file.name).toList();
        expect(
          names.where((name) => name.toLowerCase() == 'comicinfo.xml'),
          hasLength(1),
        );
        expect(names, containsAll(<String>['0001.jpg', '0002.png']));

        final summary = await inspectCbzFile(cbzFile);
        expect(summary.imagePageCount, 2);
        expect(summary.comicInfo?.title, 'New Title');
        expect(summary.comicInfo?.canonicalIds['anilist'], '999');
      },
    );

    test('injectComicInfoIntoCbz rejects traversal, symlinks, non-regular entries, and file count quota', () async {
      final traversalFile = File(path.join(tempDir.path, 'traversal.cbz'));
      final traversalArchive = Archive()
        ..addFile(ArchiveFile.bytes('../evil.jpg', jpegBytes));
      await traversalFile.writeAsBytes(
        ZipEncoder().encodeBytes(traversalArchive),
      );
      await expectLater(
        injectComicInfoIntoCbz(
          traversalFile,
          const ComicInfoMetadata(title: 'Bad'),
        ),
        throwsA(isA<ForbiddenError>()),
      );

      final symlinkFile = File(path.join(tempDir.path, 'symlink.cbz'));
      final rawZip = Uint8List.fromList(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('link.jpg', jpegBytes)),
        ),
      );
      await symlinkFile.writeAsBytes(
        patchZipCentralDirectoryEntry(
          rawZip,
          entryName: 'link.jpg',
          versionMadeBy: (3 << 8) | 20,
          externalFileAttributes: 0xA1FF << 16,
        ),
      );
      await expectLater(
        injectComicInfoIntoCbz(
          symlinkFile,
          const ComicInfoMetadata(title: 'Bad'),
        ),
        throwsA(isA<ForbiddenError>()),
      );

      final fifoFile = File(path.join(tempDir.path, 'fifo.cbz'));
      await fifoFile.writeAsBytes(
        patchZipCentralDirectoryEntry(
          rawZip,
          entryName: 'link.jpg',
          versionMadeBy: (19 << 8) | 20,
          externalFileAttributes: 0x11B6 << 16,
        ),
      );
      await expectLater(
        injectComicInfoIntoCbz(fifoFile, const ComicInfoMetadata(title: 'Bad')),
        throwsA(isA<ForbiddenError>()),
      );

      final quotaFile = File(path.join(tempDir.path, 'quota.cbz'));
      final manyArchive = Archive()
        ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
        ..addFile(ArchiveFile.bytes('0002.jpg', jpegBytes))
        ..addFile(ArchiveFile.bytes('0003.jpg', jpegBytes));
      await quotaFile.writeAsBytes(ZipEncoder().encodeBytes(manyArchive));
      await expectLater(
        injectComicInfoIntoCbz(
          quotaFile,
          const ComicInfoMetadata(title: 'Too many'),
          maxFiles: 2,
        ),
        throwsA(isA<ValidationError>()),
      );
    });
  });

  group('CbzPackager, LibraryService & MetadataHydrator', () {
    test('validates raster magic bytes, packages deterministically, scans library, and hydrates via AniList & explicit target extension', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);

      final dataDir = Directory(path.join(tempDir.path, 'data'));
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      final sourceDir = Directory(path.join(tempDir.path, 'source'));
      await sourceDir.create(recursive: true);

      // Natural sort: page2 before page10.
      await File(path.join(sourceDir.path, 'page10.png'))
          .writeAsBytes(pngBytes);
      await File(path.join(sourceDir.path, 'page2.jpg'))
          .writeAsBytes(jpegBytes);

      final komgaCalls = <String>[];
      final komgaNotifier = KomgaNotifier(
        baseUrl: 'http://komga.internal:25600',
        apiKey: 'komga-secret-key',
        libraryId: 'lib-1',
        debounceDuration: const Duration(milliseconds: 20),
        httpClient: MockClient((http.Request request) async {
          komgaCalls.add('${request.method} ${request.url.path}');
          expect(request.headers['x-api-key'], 'komga-secret-key');
          return http.Response('', 202);
        }),
      );
      addTearDown(komgaNotifier.dispose);

      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
        komgaNotifier: komgaNotifier,
      );

      final packed = await libraryService.packageAndRecord(
        CbzPackageRequest(
          providerId: 'local',
          externalId: 'RJ01234567',
          title: 'My Doujin [RJ01234567]',
          authors: const <String>['Circle A'],
          isAdult: true,
          isOneshot: true,
          sourceDirectory: sourceDir,
        ),
      );
      expect(packed.pageCount, 2);
      expect(await packed.cbzFile.exists(), isTrue);
      expect(packed.cbzFile.path, startsWith(doujinshiDir.path));

      final decodedCbz = ZipDecoder().decodeBytes(
        await packed.cbzFile.readAsBytes(),
      );
      final entryNames = decodedCbz.files.map((file) => file.name).toList();
      expect(entryNames, <String>['0001.jpg', '0002.png', 'ComicInfo.xml']);

      // Rejects disguised HTML or SVG masquerading as raster images.
      final badDir = Directory(path.join(tempDir.path, 'bad_source'));
      await badDir.create(recursive: true);
      await File(path.join(badDir.path, '0001.jpg'))
          .writeAsString('<html>evil</html>');
      await expectLater(
        libraryService.packageAndRecord(
          CbzPackageRequest(
            providerId: 'local',
            externalId: 'RJ99999999',
            title: 'Bad',
            isAdult: false,
            isOneshot: true,
            sourceDirectory: badDir,
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      final svgDir = Directory(path.join(tempDir.path, 'svg_source'));
      await svgDir.create(recursive: true);
      await File(path.join(svgDir.path, 'page.svg'))
          .writeAsString('<svg></svg>');
      await expectLater(
        libraryService.packageAndRecord(
          CbzPackageRequest(
            providerId: 'local',
            externalId: 'RJ88888888',
            title: 'Svg',
            isAdult: false,
            isOneshot: true,
            sourceDirectory: svgDir,
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      // Fresh DB scanLibrary indexes existing CBZ filenames (-ID and [RJxxxxxx]).
      final scanDb = InkarrDatabase.inMemory();
      addTearDown(scanDb.close);
      final scanService = buildTestLibraryService(
        database: scanDb,
        dataDirectory: dataDir,
        komgaNotifier: komgaNotifier,
      );
      final scanned = await scanService.scanLibrary();
      expect(scanned, 1);
      expect(scanDb.works.findByExternalId('RJ01234567'), isNotNull);

      final aniListClient = AniListClient(
        httpClient: MockClient((http.Request request) async {
          expect(request.url.host, 'graphql.anilist.co');
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Media': <String, Object?>{
                  'id': 4242,
                  'isAdult': false,
                  'siteUrl': 'https://anilist.co/manga/4242',
                  'countryOfOrigin': 'JP',
                  'description': 'Line 1<br>Line 2',
                  'genres': const <String>['Action'],
                  'startDate': const <String, Object?>{'year': 2024},
                  'title': const <String, Object?>{
                    'english': 'Hydrated Title',
                    'romaji': 'Hydrated Romaji',
                  },
                  'tags': const <Map<String, Object?>>[
                    <String, Object?>{'name': 'Comedy'},
                  ],
                  'staff': const <String, Object?>{
                    'edges': <Map<String, Object?>>[
                      <String, Object?>{
                        'role': 'Story & Art',
                        'node': <String, Object?>{
                          'name': <String, Object?>{'full': 'Mangaka Sensei'},
                        },
                      },
                    ],
                  },
                },
              },
            }),
            200,
          );
        }),
      );
      addTearDown(aniListClient.close);

      final extDir = Directory(path.join(tempDir.path, 'config', 'extensions'));
      await extDir.create(recursive: true);
      final extArtifact = File(path.join(extDir.path, 'target-ext.aix'));
      await extArtifact.writeAsBytes(<int>[1, 2, 3, 4]);
      final extSha = sha256.convert(<int>[1, 2, 3, 4]).toString();

      db.extensions.upsertDiscoveredExtension(
        repoId: 'repo-1',
        entry: DiscoveredExtensionInput(
          id: 'target-ext',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Target Source',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/target.aix',
          sha256: extSha,
          languages: const <String>['en'],
          contentRating: 'safe',
        ),
      );
      db.extensions.setInstalledArtifact(
        id: 'target-ext',
        artifactPath: extArtifact.path,
      );
      db.extensions.approveExtension('target-ext', extSha);

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-1',
                'sha256': extSha,
                'sizeBytes': 4,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/item') {
            return http.Response(
              jsonEncode(const <String, Object?>{
                'detail': <String, Object?>{
                  'providerId': 'target-ext',
                  'externalId': 'ext-99',
                  'canonicalUrl': 'https://source.example.com/ext-99',
                  'title': 'Target Hydrated Title',
                  'creators': <String>['Target Author'],
                  'tags': <String>['verified'],
                  'contentRating': 'mature',
                  'description': 'From user extension',
                  'metrics': <String, Object?>{},
                },
                'chapters': <Object?>[],
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final extensionService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extensionService.close);

      final hydrator = MetadataHydrator(
        database: db,
        cbzPackager: libraryService.cbzPackager,
        aniListClient: aniListClient,
        extensionService: extensionService,
        runnerClient: runnerClient,
        komgaNotifier: komgaNotifier,
      );

      final aniResult = await hydrator.hydrateFromAniList(
        externalId: 'RJ01234567',
        anilistId: 4242,
      );
      expect(aniResult.workRecord.title, 'Hydrated Title');
      expect(aniResult.workRecord.canonicalIds['anilist'], '4242');
      final afterAni = await inspectCbzFile(packed.cbzFile);
      expect(afterAni.comicInfo?.title, 'Hydrated Title');
      expect(afterAni.comicInfo?.summary, 'Line 1\nLine 2');
      expect(afterAni.comicInfo?.canonicalIds['anilist'], '4242');

      final targetResult = await hydrator.hydrateFromTargetSource(
        externalId: 'RJ01234567',
        targetProviderId: 'target-ext',
        targetExternalId: 'ext-99',
      );
      expect(targetResult.workRecord.hydratedSource, 'target-ext');
      expect(targetResult.workRecord.hydratedExternalId, 'ext-99');
      expect(targetResult.workRecord.canonicalIds['target-ext'], 'ext-99');
      final afterTarget = await inspectCbzFile(packed.cbzFile);
      expect(afterTarget.comicInfo?.title, 'Target Hydrated Title');
      expect(afterTarget.comicInfo?.tags, contains('verified'));

      final coverCache = CoverCacheService(
        coversDirectory: Directory(path.join(tempDir.path, 'msg_covers')),
        fetchRunnerMedia: (_) async => throw UnimplementedError(),
      );
      addTearDown(coverCache.close);
      final fulfillmentService = FulfillmentService(
        database: db,
        extensionService: extensionService,
        runnerClient: runnerClient,
        aniListClient: aniListClient,
        coverCacheService: coverCache,
        prowlarrClient: null,
        libraryService: libraryService,
        metadataHydrator: hydrator,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
        clock: () => fixedTestUtcNow,
      );
      final targetAction = await fulfillmentService.runLibraryAction(
        externalId: 'RJ01234567',
        action: 'hydrate',
        parameters: const <String, Object?>{
          'targetProviderId': 'target-ext',
          'targetExternalId': 'ext-99',
        },
      );
      expect(targetAction.message, 'Metadata refreshed from "target-ext".');
      await expectLater(
        fulfillmentService.runLibraryAction(
          externalId: 'RJ01234567',
          action: 'hydrate',
          parameters: const <String, Object?>{'targetProviderId': 'target-ext'},
        ),
        throwsA(
          isA<ValidationError>().having(
            (error) => error.message,
            'message',
            'Parameter "targetExternalId" is required when refreshing metadata from a target source extension.',
          ),
        ),
      );

      expect(await komgaNotifier.flushNow(), isTrue);
      expect(komgaCalls, contains('POST /api/v1/libraries/lib-1/scan'));
      expect(mangaDir.path, isNotEmpty);
    });

    test('re-packaging a non-oneshot chapter recounts disk CBZs without double counting', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'series_data'));
      final ch1Dir = Directory(path.join(tempDir.path, 'ch1'));
      final ch2Dir = Directory(path.join(tempDir.path, 'ch2'));
      await ch1Dir.create(recursive: true);
      await ch2Dir.create(recursive: true);
      await File(path.join(ch1Dir.path, '0001.jpg')).writeAsBytes(jpegBytes);
      await File(path.join(ch1Dir.path, '0002.png')).writeAsBytes(pngBytes);
      await File(path.join(ch2Dir.path, '0001.jpg')).writeAsBytes(jpegBytes);

      final libraryService = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );

      final first = await libraryService.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      expect(first.workRecord.chapterCount, 1);
      expect(first.workRecord.pageCount, 2);

      final redownload = await libraryService.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      expect(redownload.workRecord.chapterCount, 1);
      expect(redownload.workRecord.pageCount, 2);

      final second = await libraryService.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 2',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch2Dir,
        ),
      );
      expect(second.workRecord.chapterCount, 2);
      expect(second.workRecord.pageCount, 3);

      await File(path.join(ch1Dir.path, '0002.png')).delete();
      final replaced = await libraryService.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      expect(replaced.workRecord.chapterCount, 2);
      expect(replaced.workRecord.pageCount, 2);
    });

    test(
      'resolveWorkCbzFiles skips hidden dotfiles in series directory',
      () async {
        final dataDir = Directory(path.join(tempDir.path, 'dotfile_data'));
        final seriesDir = Directory(
          path.join(dataDir.path, 'media', 'manga', 'MySeries'),
        );
        await seriesDir.create(recursive: true);
        final validCbz = File(path.join(seriesDir.path, 'Ch01.cbz'));
        final hiddenCbz = File(path.join(seriesDir.path, '._Ch01.cbz'));
        final archiveBytes = ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
        );
        await validCbz.writeAsBytes(archiveBytes);
        await hiddenCbz.writeAsBytes(archiveBytes);

        final packager = CbzPackager(
          mangaDirectory: Directory(path.join(dataDir.path, 'media', 'manga')),
          doujinshiDirectory: Directory(path.join(dataDir.path, 'doujinshi')),
        );
        final resolved = await packager.resolveWorkCbzFiles(
          MangaWorkRecord(
            externalId: 'series-1',
            providerId: 'local',
            canonicalIds: const <String, String>{},
            title: 'MySeries',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'manga/MySeries',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
          ),
        );
        expect(
          resolved.map((file) => path.basename(file.path)).toList(),
          <String>['Ch01.cbz'],
        );
      },
    );

    test(
      'reinjectComicInfo deduplicates aliased MAL canonical note entries',
      () async {
        final db = InkarrDatabase.inMemory();
        addTearDown(db.close);
        final dataDir = Directory(path.join(tempDir.path, 'mal_data'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        await doujinshiDir.create(recursive: true);
        final cbzFile = File(path.join(doujinshiDir.path, 'Sample.cbz'));
        await cbzFile.writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()
              ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
              ..addFile(
                ArchiveFile.string(
                  'ComicInfo.xml',
                  '<ComicInfo><Title>Sample</Title>'
                      '<Notes>MAL:12345; custom-note</Notes></ComicInfo>',
                ),
              ),
          ),
        );

        db.works.upsert(
          MangaWorkRecord(
            externalId: 'mal-work',
            providerId: 'local',
            canonicalIds: const <String, String>{'myanimelist': '12345'},
            title: 'Sample',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'doujinshi/Sample.cbz',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
          ),
        );

        final komga = KomgaNotifier(baseUrl: null, apiKey: null);
        final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
        final aniListClient = AniListClient(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        );
        addTearDown(aniListClient.close);
        final extensionService = ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_mal')),
          runnerClient: runnerClient,
        );
        addTearDown(extensionService.close);

        final hydrator = MetadataHydrator(
          database: db,
          cbzPackager: CbzPackager(
            mangaDirectory: Directory(
              path.join(dataDir.path, 'media', 'manga'),
            ),
            doujinshiDirectory: doujinshiDir,
          ),
          aniListClient: aniListClient,
          extensionService: extensionService,
          runnerClient: runnerClient,
          komgaNotifier: komga,
        );

        await hydrator.reinjectComicInfo('mal-work');
        final inspected = await inspectCbzFile(cbzFile);
        final notes = inspected.comicInfo?.notes ?? '';
        expect(RegExp(r'MAL:12345').allMatches(notes), hasLength(1));
        expect(notes, contains('custom-note'));
      },
    );

    test('scanLibrary reconciles existing rows by relative_path and never pairs canonical provider with unrelated filename -ID', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'reconcile_data'));
      final seriesDir = Directory(
        path.join(dataDir.path, 'media', 'manga', 'ExtensionSeries'),
      );
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      await seriesDir.create(recursive: true);
      await doujinshiDir.create(recursive: true);

      // Existing extension-owned series without -ID in directory name.
      await File(path.join(seriesDir.path, 'Ch01.cbz')).writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
            ..addFile(
              ArchiveFile.string(
                'ComicInfo.xml',
                '<ComicInfo><Title>Ch01</Title><Series>Extension Series</Series>'
                    '<Notes>reader-ext:ext-42</Notes></ComicInfo>',
              ),
            ),
        ),
      );
      db.works.upsert(
        MangaWorkRecord(
          externalId: 'ext-42',
          providerId: 'reader-ext',
          canonicalIds: const <String, String>{'reader-ext': 'ext-42'},
          title: 'Extension Series',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/ExtensionSeries',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );

      // Doujinshi with explicit filename -ID AND unrelated ComicInfo AniList canonical ID.
      await File(path.join(doujinshiDir.path, 'Tagged Work -ID FILE99.cbz'))
          .writeAsBytes(
            ZipEncoder().encodeBytes(
              Archive()
                ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
                ..addFile(
                  ArchiveFile.string(
                    'ComicInfo.xml',
                    '<ComicInfo><Title>Tagged Work</Title>'
                        '<Notes>AniList:12345</Notes></ComicInfo>',
                  ),
                ),
            ),
          );

      final service = LibraryService(
        database: db,
        cbzPackager: CbzPackager(
          mangaDirectory: Directory(path.join(dataDir.path, 'media', 'manga')),
          doujinshiDirectory: doujinshiDir,
        ),
        libraryScanner: LibraryScanner(
          mangaDirectory: Directory(path.join(dataDir.path, 'media', 'manga')),
          doujinshiDirectory: doujinshiDir,
        ),
        komgaNotifier: KomgaNotifier(baseUrl: null, apiKey: null),
        clock: () => fixedTestUtcNow,
      );

      final scannedCount = await service.scanLibrary();
      expect(scannedCount, 2);

      final allWorks = db.works.list(limit: 20);
      expect(allWorks, hasLength(2));
      expect(db.works.findByKey('reader-ext', 'ext-42'), isNotNull);
      expect(db.works.findByKey('local', 'FILE99'), isNotNull);
      expect(db.works.findByKey('anilist', 'FILE99'), isNull);
      expect(
        db.works.findByKey('local', 'FILE99')!.canonicalIds['anilist'],
        '12345',
      );
    });

    test('scanLibrary keeps authoritative resolvedProviderId over conflicting ComicInfo Notes', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'auth_id_data'));
      final seriesDir = Directory(
        path.join(dataDir.path, 'media', 'manga', 'AuthoritativeSeries'),
      );
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      await seriesDir.create(recursive: true);
      await doujinshiDir.create(recursive: true);

      await File(path.join(seriesDir.path, 'Ch01.cbz')).writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
            ..addFile(
              ArchiveFile.string(
                'ComicInfo.xml',
                '<ComicInfo><Title>Ch01</Title><Series>Auth Series</Series>'
                    '<Notes>reader-ext:spoofed-id</Notes></ComicInfo>',
              ),
            ),
        ),
      );
      db.works.upsert(
        MangaWorkRecord(
          externalId: 'real-42',
          providerId: 'reader-ext',
          canonicalIds: const <String, String>{'reader-ext': 'real-42'},
          title: 'Auth Series',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/AuthoritativeSeries',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );

      final service = LibraryService(
        database: db,
        cbzPackager: CbzPackager(
          mangaDirectory: Directory(path.join(dataDir.path, 'media', 'manga')),
          doujinshiDirectory: doujinshiDir,
        ),
        libraryScanner: LibraryScanner(
          mangaDirectory: Directory(path.join(dataDir.path, 'media', 'manga')),
          doujinshiDirectory: doujinshiDir,
        ),
        komgaNotifier: KomgaNotifier(baseUrl: null, apiKey: null),
        clock: () => fixedTestUtcNow,
      );

      expect(await service.scanLibrary(), 1);
      final refreshed = db.works.findByKey('reader-ext', 'real-42')!;
      expect(refreshed.canonicalIds['reader-ext'], 'real-42');
    });

    test('packages new series with -ID suffix, isolates identical titles, preserves legacy folder, and rejects unsafe existingSeriesFolder', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'series_id_data'));
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final ch1Dir = Directory(path.join(tempDir.path, 'series_id_ch1'));
      final ch2Dir = Directory(path.join(tempDir.path, 'series_id_ch2'));
      await ch1Dir.create(recursive: true);
      await ch2Dir.create(recursive: true);
      await File(path.join(ch1Dir.path, '0001.jpg')).writeAsBytes(jpegBytes);
      await File(path.join(ch2Dir.path, '0001.png')).writeAsBytes(pngBytes);

      final service = buildTestLibraryService(
        database: db,
        dataDirectory: dataDir,
      );

      final firstSeries = await service.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'ext-101',
          title: 'Same Title',
          series: 'Same Title',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      final secondSeries = await service.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'ext-202',
          title: 'Same Title',
          series: 'Same Title',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch2Dir,
        ),
      );

      expect(
        firstSeries.workRecord.relativePath,
        'manga/Same Title -ID ext-101',
      );
      expect(
        secondSeries.workRecord.relativePath,
        'manga/Same Title -ID ext-202',
      );
      expect(
        path.normalize(firstSeries.cbzFile.path),
        isNot(equals(path.normalize(secondSeries.cbzFile.path))),
      );
      expect(
        path.basename(firstSeries.cbzFile.parent.path),
        'Same Title -ID ext-101',
      );
      expect(
        path.basename(secondSeries.cbzFile.parent.path),
        'Same Title -ID ext-202',
      );
      expect(await firstSeries.cbzFile.exists(), isTrue);
      expect(await secondSeries.cbzFile.exists(), isTrue);

      // Existing legacy DB row keeps writing into its original folder in place.
      db.works.upsert(
        MangaWorkRecord(
          externalId: 'legacy-42',
          providerId: 'reader-ext',
          canonicalIds: const <String, String>{'reader-ext': 'legacy-42'},
          title: 'Legacy Series',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/Legacy Series',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );
      final legacyUpdated = await service.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'legacy-42',
          title: 'Legacy Series',
          series: 'Legacy Series',
          chapterLabel: 'Chapter 2',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch2Dir,
        ),
      );
      expect(legacyUpdated.workRecord.relativePath, 'manga/Legacy Series');
      expect(path.basename(legacyUpdated.cbzFile.parent.path), 'Legacy Series');
      expect(
        Directory(path.join(mangaDir.path, 'Legacy Series -ID legacy-42'))
            .existsSync(),
        isFalse,
      );

      // Reject unsafe existingSeriesFolder values.
      for (final unsafeFolder in <String>[
        '../evil',
        'nested/dir',
        r'nested\dir',
        '.',
        '..',
      ]) {
        await expectLater(
          service.cbzPackager.packageDirectory(
            CbzPackageRequest(
              providerId: 'reader-ext',
              externalId: 'safe-id',
              title: 'Unsafe',
              isAdult: false,
              isOneshot: false,
              existingSeriesFolder: unsafeFolder,
              sourceDirectory: ch1Dir,
            ),
          ),
          throwsA(isA<ForbiddenError>()),
        );
      }

      // Existing manga/ row pointing to a regular .cbz file or '.' / '..'
      // falls back cleanly to manga/<safeSeries> -ID <safeId>/<chapter>.cbz.
      await mangaDir.create(recursive: true);
      final existingCbzFile = File(
        path.join(mangaDir.path, 'MyManga -ID ext-cbz-fallback.cbz'),
      );
      await existingCbzFile.writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
        ),
      );
      db.works.upsert(
        MangaWorkRecord(
          externalId: 'ext-cbz-fallback',
          providerId: 'reader-ext',
          canonicalIds: const <String, String>{
            'reader-ext': 'ext-cbz-fallback',
          },
          title: 'MyManga',
          authors: const <String>[],
          artists: const <String>[],
          tags: const <String>[],
          isAdult: false,
          relativePath: 'manga/MyManga -ID ext-cbz-fallback.cbz',
          pageCount: 1,
          chapterCount: 1,
          updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
        ),
      );
      final cbzFallback = await service.packageAndRecord(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'ext-cbz-fallback',
          title: 'MyManga',
          series: 'MyManga',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      expect(
        cbzFallback.workRecord.relativePath,
        'manga/MyManga -ID ext-cbz-fallback',
      );
      expect(
        path.basename(cbzFallback.cbzFile.parent.path),
        'MyManga -ID ext-cbz-fallback',
      );
      expect(path.basename(cbzFallback.cbzFile.path), 'Chapter 1.cbz');
      expect(await cbzFallback.cbzFile.exists(), isTrue);

      for (final dotSegment in <String>['.', '..']) {
        final extId = dotSegment == '.' ? 'ext-dot-cur' : 'ext-dot-parent';
        db.works.upsert(
          MangaWorkRecord(
            externalId: extId,
            providerId: 'reader-ext',
            canonicalIds: <String, String>{'reader-ext': extId},
            title: 'DotFallback',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'manga/$dotSegment',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: formatSqliteUtcTimestamp(fixedTestUtcNow),
          ),
        );
        final dotFallback = await service.packageAndRecord(
          CbzPackageRequest(
            providerId: 'reader-ext',
            externalId: extId,
            title: 'DotFallback',
            series: 'DotFallback',
            chapterLabel: 'Chapter 1',
            isAdult: false,
            isOneshot: false,
            sourceDirectory: ch1Dir,
          ),
        );
        expect(
          dotFallback.workRecord.relativePath,
          'manga/DotFallback -ID $extId',
        );
        expect(
          path.basename(dotFallback.cbzFile.parent.path),
          'DotFallback -ID $extId',
        );
        expect(await dotFallback.cbzFile.exists(), isTrue);
      }
    });

    test('LibraryScanner recovers matching canonical providerId from -ID folder and falls back to local on unrelated provider', () async {
      final dataDir = Directory(path.join(tempDir.path, 'scan_id_data'));
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      final matchedDir = Directory(
        path.join(mangaDir.path, 'Matched Series -ID ext-77'),
      );
      final unrelatedDir = Directory(
        path.join(mangaDir.path, 'Unrelated Series -ID folder-99'),
      );
      await matchedDir.create(recursive: true);
      await unrelatedDir.create(recursive: true);
      await doujinshiDir.create(recursive: true);

      await File(path.join(matchedDir.path, 'Ch01.cbz')).writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
            ..addFile(
              ArchiveFile.string(
                'ComicInfo.xml',
                '<ComicInfo><Title>Ch01</Title><Series>Matched Series</Series>'
                    '<Notes>mangadex:ext-77; anilist:555</Notes></ComicInfo>',
              ),
            ),
        ),
      );
      await File(path.join(unrelatedDir.path, 'Ch01.cbz')).writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()
            ..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes))
            ..addFile(
              ArchiveFile.string(
                'ComicInfo.xml',
                '<ComicInfo><Title>Ch01</Title><Series>Unrelated Series</Series>'
                    '<Notes>anilist:12345</Notes></ComicInfo>',
              ),
            ),
        ),
      );

      final scanner = LibraryScanner(
        mangaDirectory: mangaDir,
        doujinshiDirectory: doujinshiDir,
      );
      final works = await scanner.scan();
      expect(works, hasLength(2));

      final matched = works.firstWhere((work) => work.externalId == 'ext-77');
      expect(matched.providerId, 'mangadex');
      expect(matched.canonicalIds['anilist'], '555');

      final unrelated = works.firstWhere(
        (work) => work.externalId == 'folder-99',
      );
      expect(unrelated.providerId, 'local');
      expect(unrelated.canonicalIds['anilist'], '12345');
    });

    test('hydrateFromAniList caches cover on disk, preserves coverRef across rescan, and serves across fresh CoverCacheService', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'hyd_cover_data'));
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
      final seriesDir = Directory(path.join(mangaDir.path, 'Hydrate Cover'));
      final coversDir = Directory(path.join(tempDir.path, 'hyd_covers'));
      await seriesDir.create(recursive: true);
      await doujinshiDir.create(recursive: true);

      await File(path.join(seriesDir.path, 'Ch01.cbz')).writeAsBytes(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
        ),
      );

      final coverCache = CoverCacheService(
        coversDirectory: coversDir,
        fetchRunnerMedia: (_) async => throw UnimplementedError(),
        directCoverHostsResolver: () async => const <String>{'s4.anilist.co'},
        publicHttpClient: MockClient((http.Request request) async {
          if (request.url.toString() ==
              'https://s4.anilist.co/cover/series.png') {
            return http.Response.bytes(pngBytes, 200);
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(coverCache.close);

      final packager = CbzPackager(
        mangaDirectory: mangaDir,
        doujinshiDirectory: doujinshiDir,
      );
      final scanner = LibraryScanner(
        mangaDirectory: mangaDir,
        doujinshiDirectory: doujinshiDir,
      );
      final komgaNotifier = KomgaNotifier(baseUrl: null, apiKey: null);
      final libraryService = LibraryService(
        database: db,
        cbzPackager: packager,
        libraryScanner: scanner,
        komgaNotifier: komgaNotifier,
        clock: () => fixedTestUtcNow,
      );
      await libraryService.scanLibrary();

      final aniListClient = AniListClient(
        httpClient: MockClient((http.Request request) async {
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Page': <String, Object?>{
                  'media': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 7788,
                      'isAdult': false,
                      'siteUrl': 'https://anilist.co/manga/7788',
                      'countryOfOrigin': 'JP',
                      'title': <String, Object?>{'english': 'Hydrate Cover'},
                      'coverImage': <String, Object?>{
                        'extraLarge': 'https://s4.anilist.co/cover/series.png',
                      },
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

      final runnerClient = RunnerRpcClient(
        baseUrl: null,
        token: null,
        httpClient: MockClient((_) async => http.Response('unused', 404)),
      );
      final extensionService = ExtensionService(
        database: db,
        extensionsDirectory: Directory(path.join(tempDir.path, 'hyd_ext')),
        runnerClient: runnerClient,
      );
      addTearDown(extensionService.close);

      final hydrator = MetadataHydrator(
        database: db,
        cbzPackager: packager,
        aniListClient: aniListClient,
        extensionService: extensionService,
        runnerClient: runnerClient,
        komgaNotifier: komgaNotifier,
        coverCacheService: coverCache,
        clock: () => fixedTestUtcNow,
      );

      final result = await hydrator.hydrateFromAniList(
        externalId: 'Hydrate Cover',
        providerId: 'local',
      );
      final persistedRef = result.workRecord.coverRef;
      expect(persistedRef, isNotNull);
      expect(persistedRef, hasLength(64));

      // Rescan preserves persisted coverRef and emits &ref=... in coverUrl.
      await libraryService.scanLibrary();
      final afterScan = db.works.findByKey('local', 'Hydrate Cover')!;
      expect(afterScan.coverRef, persistedRef);
      final libraryDto = afterScan.toFulfillmentLibraryItem();
      expect(libraryDto.coverRef, persistedRef);
      expect(libraryDto.coverUrl, contains('&ref=$persistedRef'));

      // Fresh CoverCacheService (simulating server restart) serves hydrated cover from disk.
      final freshCoverCache = CoverCacheService(
        coversDirectory: coversDir,
        fetchRunnerMedia: (_) async => throw UnimplementedError(),
      );
      addTearDown(freshCoverCache.close);
      final fulfillmentService = FulfillmentService(
        database: db,
        extensionService: extensionService,
        runnerClient: runnerClient,
        aniListClient: aniListClient,
        coverCacheService: freshCoverCache,
        prowlarrClient: null,
        libraryService: libraryService,
        metadataHydrator: hydrator,
        webhookDispatcher: WebhookDispatcher(
          webhookUrl: null,
          webhookSecret: null,
          instanceId: 'inkarr',
        ),
      );
      final served = await fulfillmentService.getLibraryCover(
        'Hydrate Cover',
        providerId: 'local',
      );
      expect(served.contentType, 'image/png');
      expect(served.bytes, pngBytes);
    });

    test('migrates Inkarr.db from v2 to v3 adding nullable cover_ref', () {
      final dbFile = File(path.join(tempDir.path, 'inkarr_v2.db'));
      final manager = SqliteDatabaseManager.open(dbFile.path);
      manager.migrate(inkarrMigrations.take(2).toList());
      manager.database.execute(
        'INSERT INTO manga_works ('
        '  external_id, provider_id, canonical_ids_json, title, subtitle, '
        '  authors_json, artists_json, tags_json, language, is_adult, '
        '  relative_path, page_count, chapter_count, komga_book_id, '
        '  komga_series_id, hydrated_source, hydrated_external_id, updated_at'
        ') VALUES (?, ?, ?, ?, NULL, ?, ?, ?, NULL, 0, ?, 10, 1, NULL, NULL, NULL, NULL, ?);',
        <Object?>[
          'legacy-1',
          'local',
          '{}',
          'Legacy Manga',
          '[]',
          '[]',
          '[]',
          'manga/Legacy Manga',
          formatSqliteUtcTimestamp(fixedTestUtcNow),
        ],
      );
      manager.close();

      final migrated = InkarrDatabase.open(
        dbFile.path,
        clock: () => fixedTestUtcNow,
      );
      addTearDown(migrated.close);
      final work = migrated.works.findByKey('local', 'legacy-1')!;
      expect(work.title, 'Legacy Manga');
      expect(work.coverRef, isNull);
    });

    test('migrates Inkarr.db from v3 to v4 adding allowed_hosts_json defaulting to []', () {
      final dbFile = File(path.join(tempDir.path, 'inkarr_v3.db'));
      final manager = SqliteDatabaseManager.open(dbFile.path);
      manager.migrate(inkarrMigrations.take(3).toList());
      manager.database.execute(
        'INSERT INTO installed_extensions ('
        '  id, repo_id, ecosystem, name, version, download_url, sha256, '
        '  approved_sha256, status, languages_json, content_rating, '
        '  api_family, settings_json, artifact_path, updated_at'
        ') VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, NULL, ?, NULL, ?);',
        <Object?>[
          'legacy-ext',
          'repo-1',
          'aidoku',
          'Legacy Ext',
          '1.0.0',
          'https://repo.example.com/legacy.aix',
          'a' * 64,
          'pending_approval',
          '["en"]',
          'safe',
          '{}',
          formatSqliteUtcTimestamp(fixedTestUtcNow),
        ],
      );
      manager.close();

      final migrated = InkarrDatabase.open(
        dbFile.path,
        clock: () => fixedTestUtcNow,
      );
      addTearDown(migrated.close);
      final ext = migrated.extensions.getExtension('legacy-ext')!;
      expect(ext.allowedHosts, isEmpty);
      expect(ext.toJson()['allowedHosts'], isEmpty);
    });

    test('LibraryScanner groups nested manga folders, disambiguates duplicate local IDs, and scanLibrary prunes only superseded container rows', () async {
      final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
      addTearDown(db.close);
      final dataDir = Directory(path.join(tempDir.path, 'nested_scan_data'));
      final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
      final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));

      final uniqueNestedDir = Directory(
        path.join(mangaDir.path, 'mangas', 'SourceA', 'Unique Series'),
      );
      final dupSourceADir = Directory(
        path.join(mangaDir.path, 'mangas', 'SourceA', 'Shared Title'),
      );
      final dupSourceBDir = Directory(
        path.join(mangaDir.path, 'mangas', 'SourceB', 'Shared Title'),
      );
      final dupCodeADir = Directory(
        path.join(mangaDir.path, 'mangas', 'SourceA', 'Work [RJ123456]'),
      );
      final dupCodeBDir = Directory(
        path.join(mangaDir.path, 'mangas', 'SourceB', 'Work [RJ123456]'),
      );
      final activeRootSeriesDir = Directory(
        path.join(mangaDir.path, 'Active Series'),
      );
      await uniqueNestedDir.create(recursive: true);
      await dupSourceADir.create(recursive: true);
      await dupSourceBDir.create(recursive: true);
      await dupCodeADir.create(recursive: true);
      await dupCodeBDir.create(recursive: true);
      await activeRootSeriesDir.create(recursive: true);
      await doujinshiDir.create(recursive: true);

      final cbzBytes = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
      );
      await File(path.join(uniqueNestedDir.path, 'Ch01.cbz'))
          .writeAsBytes(cbzBytes);
      await File(path.join(uniqueNestedDir.path, 'Ch02.cbz'))
          .writeAsBytes(cbzBytes);
      await File(path.join(dupSourceADir.path, 'Ch01.cbz'))
          .writeAsBytes(cbzBytes);
      await File(path.join(dupSourceBDir.path, 'Ch01.cbz'))
          .writeAsBytes(cbzBytes);
      await File(path.join(dupCodeADir.path, 'Ch01.cbz'))
          .writeAsBytes(cbzBytes);
      await File(path.join(dupCodeBDir.path, 'Ch01.cbz'))
          .writeAsBytes(cbzBytes);
      await File(path.join(activeRootSeriesDir.path, 'Ch01.cbz'))
          .writeAsBytes(cbzBytes);
      await File(path.join(mangaDir.path, 'Standalone.cbz'))
          .writeAsBytes(cbzBytes);

      final nowIso = formatSqliteUtcTimestamp(fixedTestUtcNow);
      db.works
        ..upsert(
          MangaWorkRecord(
            externalId: 'mangas',
            providerId: 'local',
            canonicalIds: const <String, String>{},
            title: 'mangas',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'manga/mangas',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: nowIso,
          ),
        )
        ..upsert(
          MangaWorkRecord(
            externalId: 'SourceA',
            providerId: 'local',
            canonicalIds: const <String, String>{},
            title: 'SourceA',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'manga/mangas/SourceA',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: nowIso,
          ),
        )
        ..upsert(
          MangaWorkRecord(
            externalId: 'Missing Series',
            providerId: 'local',
            canonicalIds: const <String, String>{},
            title: 'Missing Series',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'manga/Missing Series',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: nowIso,
          ),
        )
        ..upsert(
          MangaWorkRecord(
            externalId: 'ma',
            providerId: 'local',
            canonicalIds: const <String, String>{},
            title: 'ma',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: false,
            relativePath: 'manga/ma',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: nowIso,
          ),
        )
        ..upsert(
          MangaWorkRecord(
            externalId: 'Missing Doujin',
            providerId: 'local',
            canonicalIds: const <String, String>{},
            title: 'Missing Doujin',
            authors: const <String>[],
            artists: const <String>[],
            tags: const <String>[],
            isAdult: true,
            relativePath: 'doujinshi/Missing Doujin.cbz',
            pageCount: 1,
            chapterCount: 1,
            updatedAt: nowIso,
          ),
        );

      final service = LibraryService(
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

      final scannedCount = await service.scanLibrary();
      expect(scannedCount, 7);

      // Unique nested series keeps its unsuffixed local ID and groups chapters.
      final uniqueWork = db.works.findByRelativePath(
        'manga/mangas/SourceA/Unique Series',
      );
      expect(uniqueWork, isNotNull);
      expect(uniqueWork!.externalId, 'Unique Series');
      expect(uniqueWork.title, 'Unique Series');
      expect(uniqueWork.chapterCount, 2);
      expect(uniqueWork.pageCount, 2);

      // Duplicate local basenames are deterministically disambiguated by relativePath hash.
      const pathA = 'manga/mangas/SourceA/Shared Title';
      const pathB = 'manga/mangas/SourceB/Shared Title';
      final dupA = db.works.findByRelativePath(pathA);
      final dupB = db.works.findByRelativePath(pathB);
      expect(dupA, isNotNull);
      expect(dupB, isNotNull);
      expect(
        dupA!.externalId,
        'Shared Title-${sha256Hex(pathA).substring(0, 8)}',
      );
      expect(
        dupB!.externalId,
        'Shared Title-${sha256Hex(pathB).substring(0, 8)}',
      );
      expect(dupA.externalId, isNot(equals(dupB.externalId)));

      // Duplicate local work codes also disambiguate canonicalIds['local'].
      const codePathA = 'manga/mangas/SourceA/Work [RJ123456]';
      const codePathB = 'manga/mangas/SourceB/Work [RJ123456]';
      final codeA = db.works.findByRelativePath(codePathA);
      final codeB = db.works.findByRelativePath(codePathB);
      expect(codeA, isNotNull);
      expect(codeB, isNotNull);
      final expectedCodeIdA =
          'RJ123456-${sha256Hex(codePathA).substring(0, 8)}';
      final expectedCodeIdB =
          'RJ123456-${sha256Hex(codePathB).substring(0, 8)}';
      expect(codeA!.externalId, expectedCodeIdA);
      expect(codeA.canonicalIds['local'], expectedCodeIdA);
      expect(codeB!.externalId, expectedCodeIdB);
      expect(codeB.canonicalIds['local'], expectedCodeIdB);

      // Direct-root manga file remains a single-file work.
      final standalone = db.works.findByRelativePath('manga/Standalone.cbz');
      expect(standalone, isNotNull);
      expect(standalone!.chapterCount, 1);

      // Superseded container rows are pruned; unrelated rows remain intact.
      expect(db.works.findByRelativePath('manga/mangas'), isNull);
      expect(db.works.findByRelativePath('manga/mangas/SourceA'), isNull);
      expect(db.works.findByRelativePath('manga/Missing Series'), isNotNull);
      expect(db.works.findByRelativePath('manga/ma'), isNotNull);
      expect(db.works.findByRelativePath('manga/Active Series'), isNotNull);
      expect(
        db.works.findByRelativePath('doujinshi/Missing Doujin.cbz'),
        isNotNull,
      );
    });

    test(
      'MetadataHydrator redacts secrets when logging cover cache failures',
      () async {
        const secret = 'hydra-cover-secret-9876';
        final db = InkarrDatabase.inMemory(clock: () => fixedTestUtcNow);
        addTearDown(db.close);
        final dataDir = Directory(path.join(tempDir.path, 'hyd_redact_data'));
        final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        final seriesDir = Directory(path.join(mangaDir.path, 'Redact Work'));
        await seriesDir.create(recursive: true);
        await doujinshiDir.create(recursive: true);
        await File(path.join(seriesDir.path, 'Ch01.cbz')).writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()..addFile(ArchiveFile.bytes('0001.jpg', jpegBytes)),
          ),
        );
        final packager = CbzPackager(
          mangaDirectory: mangaDir,
          doujinshiDirectory: doujinshiDir,
        );
        final komgaNotifier = KomgaNotifier(baseUrl: null, apiKey: null);
        final libraryService = LibraryService(
          database: db,
          cbzPackager: packager,
          libraryScanner: LibraryScanner(
            mangaDirectory: mangaDir,
            doujinshiDirectory: doujinshiDir,
          ),
          komgaNotifier: komgaNotifier,
          clock: () => fixedTestUtcNow,
        );
        await libraryService.scanLibrary();

        final redactor = SecretRedactor(<String>[secret]);
        final logs = <String>[];
        final logger = Logger('inkarr.hydrator.test')
          ..onRecord.listen((record) => logs.add(record.message));
        final coverCache = CoverCacheService(
          coversDirectory: Directory(path.join(tempDir.path, 'hyd_redact_cov')),
          fetchRunnerMedia: (_) async => throw UpstreamError('boom $secret'),
          directCoverHostsResolver: () async => const <String>{'s4.anilist.co'},
          redactor: redactor,
          publicHttpClient: MockClient(
            (_) async => throw SocketException('network leak $secret'),
          ),
        );
        addTearDown(coverCache.close);
        final aniListClient = AniListClient(
          httpClient: MockClient((_) async {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'Media': <String, Object?>{
                    'id': 9001,
                    'isAdult': false,
                    'siteUrl': 'https://anilist.co/manga/9001',
                    'countryOfOrigin': 'JP',
                    'title': <String, Object?>{'english': 'Redact Work'},
                    'coverImage': <String, Object?>{
                      'extraLarge': 'https://s4.anilist.co/cover/redact.png',
                    },
                  },
                },
              }),
              200,
            );
          }),
        );
        addTearDown(aniListClient.close);
        final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
        final extService = ExtensionService(
          database: db,
          extensionsDirectory: Directory(
            path.join(tempDir.path, 'hyd_redact_e'),
          ),
          runnerClient: runnerClient,
        );
        addTearDown(extService.close);
        final hydrator = MetadataHydrator(
          database: db,
          cbzPackager: packager,
          aniListClient: aniListClient,
          extensionService: extService,
          runnerClient: runnerClient,
          komgaNotifier: komgaNotifier,
          coverCacheService: coverCache,
          redactor: redactor,
          logger: logger,
          clock: () => fixedTestUtcNow,
        );

        await hydrator.hydrateFromAniList(
          externalId: 'Redact Work',
          providerId: 'local',
          anilistId: 9001,
        );
        expect(logs, isNotEmpty);
        expect(logs.join('\n'), contains('[REDACTED]'));
        expect(logs.join('\n'), isNot(contains(secret)));
      },
    );
  });
}
