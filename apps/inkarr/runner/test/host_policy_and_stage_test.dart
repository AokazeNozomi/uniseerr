import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr_runner/inkarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';
import 'test_zip_builder.dart';

void main() {
  late Directory tempDirectory;

  setUp(() {
    tempDirectory = createPackageTestTempDir('inkarr_stage_');
  });

  group('host policy and SSRF checks', () {
    test('normalizes exact hosts and subdomain wildcards', () {
      final normalized = normalizeAllowedHosts(const <String>[
        ' Manga.Example.COM. ',
        '*.CDN.example.com',
        'manga.example.com',
      ]);
      expect(
        normalized,
        equals(const <String>['manga.example.com', '*.cdn.example.com']),
      );
      expect(isHostAllowedByPatterns('manga.example.com', normalized), isTrue);
      expect(
        isHostAllowedByPatterns('img1.cdn.example.com', normalized),
        isTrue,
      );
      expect(isHostAllowedByPatterns('cdn.example.com', normalized), isFalse);
      expect(
        isHostAllowedByPatterns('evilcdn.example.com', normalized),
        isFalse,
      );
    });

    test(
      'rejects single-label, reserved domains, wildcards, and non-public IPs',
      () {
        expect(
          () => normalizeAllowedHosts(const <String>[]),
          throwsA(isA<ValidationError>()),
        );
        for (final bad in const <String>[
          '*',
          '*.',
          '*.93.184.216.34',
          'localhost',
          'sub.localhost',
          'nas.local',
          'service.internal',
          'router.home.arpa',
          'intranet',
          'komga',
          '*.local',
          '*.internal',
          '*.home.arpa',
          '127.0.0.1',
          '169.254.169.254',
          '10.0.0.1',
          '172.16.0.1',
          '192.168.1.1',
          '100.64.0.1',
          '0.0.0.0',
          '::1',
          'fc00::1',
          'fe80::1',
        ]) {
          expect(
            () => normalizeAllowedHosts(<String>[bad]),
            throwsA(isA<ValidationError>()),
            reason: 'Expected "$bad" to be rejected',
          );
          expect(
            () =>
                validatePublicHttpUrlWithDomainPolicy('http://$bad/repo.json'),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected URL for "$bad" to be blocked',
          );
        }
        expect(
          normalizeAllowedHosts(const <String>['93.184.216.34']),
          equals(const <String>['93.184.216.34']),
        );
      },
    );

    test(
      'DNS-checks JP_PROXY_URL hop and target before proxy connection',
      () async {
        expect(
          () => validateProxyUri('http://127.0.0.1:8888'),
          throwsA(isA<ForbiddenError>()),
        );
        expect(
          () => validateProxyUri('http://proxy.internal:8888'),
          throwsA(isA<ForbiddenError>()),
        );
        expect(
          () => validateProxyUri('http://gluetun:8888'),
          throwsA(isA<ForbiddenError>()),
        );

        var proxyCalled = false;
        final executorWithBadProxyDns = OutboundHttpExecutor(
          jpProxyUri: Uri.parse('http://proxy.example.com:8888'),
          directClient: MockClient((_) async => http.Response('blocked', 403)),
          proxyClient: MockClient((_) async {
            proxyCalled = true;
            return http.Response('ok', 200);
          }),
          dnsLookup: (host) async {
            if (host == 'proxy.example.com') {
              return <InternetAddress>[InternetAddress('10.0.0.5')];
            }
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          },
        );
        addTearDown(executorWithBadProxyDns.close);

        await expectLater(
          executorWithBadProxyDns.execute(
            url: 'https://img.example.com/page.png',
            allowedHosts: const <String>['img.example.com'],
            jpProxyPolicy: JpProxyPolicy.fallback403451,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
        expect(proxyCalled, isFalse);

        final executorWithBadTargetDns = OutboundHttpExecutor(
          jpProxyUri: Uri.parse('http://proxy.example.com:8888'),
          proxyClient: MockClient((_) async {
            proxyCalled = true;
            return http.Response('ok', 200);
          }),
          dnsLookup: (host) async {
            if (host == 'proxy.example.com') {
              return <InternetAddress>[InternetAddress('93.184.216.34')];
            }
            return <InternetAddress>[InternetAddress('127.0.0.1')];
          },
        );
        addTearDown(executorWithBadTargetDns.close);

        await expectLater(
          executorWithBadTargetDns.execute(
            url: 'https://img.example.com/page.png',
            allowedHosts: const <String>['img.example.com'],
            jpProxyPolicy: JpProxyPolicy.always,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
        expect(proxyCalled, isFalse);
      },
    );
  });

  group('ArtifactStageStore', () {
    test(
      'stages, verifies SHA-256, reloads, lists, and deletes artifact',
      () async {
        final store = ArtifactStageStore(stageDirectory: tempDirectory);
        final bytes = buildSampleAixZip(id: 'demo.reader');
        final digest = sha256.convert(bytes).toString();

        final response = await store.stage(
          StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'demo.reader',
            expectedSha256: digest.toUpperCase(),
            base64Bytes: base64Encode(bytes),
          ),
        );
        expect(response.sha256, equals(digest));
        expect(response.sizeBytes, equals(bytes.length));
        expect(
          await store.listStagedIds(),
          equals(<String>[response.stagedId]),
        );

        final loaded = await store.loadArtifact(response.stagedId);
        expect(loaded.ecosystem, equals('aidoku'));
        expect(loaded.artifactId, equals('demo.reader'));
        expect(loaded.sha256, equals(digest));
        expect(loaded.bytes, equals(bytes));

        await store.delete(response.stagedId);
        expect(await store.listStagedIds(), isEmpty);
        await expectLater(
          store.loadArtifact(response.stagedId),
          throwsA(isA<NotFoundError>()),
        );
      },
    );

    test('rejects SHA-256 mismatch without persisting', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildSampleAixZip();

      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'demo.reader',
            expectedSha256: '0' * 64,
            base64Bytes: base64Encode(bytes),
          ),
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(await store.listStagedIds(), isEmpty);
    });

    test('enforces maxStagedArtifacts capacity (64 default) and idempotent restage', () async {
      expect(ArtifactStageStore.defaultMaxStagedArtifacts, equals(64));
      expect(
        ArtifactStageStore.defaultMaxArtifactBytes,
        equals(32 * 1024 * 1024),
      );

      final store = ArtifactStageStore(
        stageDirectory: tempDirectory,
        maxStagedArtifacts: 1,
      );
      final first = buildSampleAixZip(id: 'ext.one');
      final second = buildSampleAixZip(id: 'ext.two');
      final firstDigest = sha256.convert(first).toString();

      await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'ext.one',
          expectedSha256: firstDigest,
          base64Bytes: base64Encode(first),
        ),
      );
      await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'ext.one',
          expectedSha256: firstDigest,
          base64Bytes: base64Encode(first),
        ),
      );
      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'ext.two',
            expectedSha256: sha256.convert(second).toString(),
            base64Bytes: base64Encode(second),
          ),
        ),
        throwsA(isA<ConflictError>()),
      );
    });

    test(
      'rejects ZIP traversal, symlinks, FIFOs, and Darwin non-regular unixMode',
      () async {
        final store = ArtifactStageStore(stageDirectory: tempDirectory);

        final traversal = buildSampleAixZip(
          extraEntries: <RawZipEntry>[
            RawZipEntry(
              name: 'Payload/../escape.wasm',
              data: Uint8List.fromList(utf8.encode('bad')),
            ),
          ],
        );
        await expectLater(
          store.stage(
            StageArtifactRequest(
              ecosystem: 'aidoku',
              artifactId: 'bad.traversal',
              expectedSha256: sha256.convert(traversal).toString(),
              base64Bytes: base64Encode(traversal),
            ),
          ),
          throwsA(isA<ForbiddenError>()),
        );

        for (final osId in const <int>[3, 19]) {
          final symlink = buildSampleAixZip(
            extraEntries: <RawZipEntry>[
              RawZipEntry(
                name: 'Payload/link',
                data: Uint8List.fromList(utf8.encode('/etc/passwd')),
                versionMadeBy: (osId << 8) | 20,
                externalFileAttributes: 0xA1FF << 16,
              ),
            ],
          );
          await expectLater(
            store.stage(
              StageArtifactRequest(
                ecosystem: 'aidoku',
                artifactId: 'bad.symlink.$osId',
                expectedSha256: sha256.convert(symlink).toString(),
                base64Bytes: base64Encode(symlink),
              ),
            ),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected symlink with OS id $osId to be rejected',
          );

          final fifo = buildSampleAixZip(
            extraEntries: <RawZipEntry>[
              RawZipEntry(
                name: 'Payload/pipe',
                data: Uint8List(0),
                versionMadeBy: (osId << 8) | 20,
                externalFileAttributes: 0x1180 << 16,
              ),
            ],
          );
          await expectLater(
            store.stage(
              StageArtifactRequest(
                ecosystem: 'aidoku',
                artifactId: 'bad.fifo.$osId',
                expectedSha256: sha256.convert(fifo).toString(),
                base64Bytes: base64Encode(fifo),
              ),
            ),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected FIFO with OS id $osId to be rejected',
          );

          final socketMode = buildSampleAixZip(
            extraEntries: <RawZipEntry>[
              RawZipEntry(
                name: 'Payload/sock',
                data: Uint8List(0),
                versionMadeBy: (osId << 8) | 20,
                externalFileAttributes: 0xC1FF << 16,
              ),
            ],
          );
          await expectLater(
            store.stage(
              StageArtifactRequest(
                ecosystem: 'paperback',
                artifactId: 'bad.socket.$osId',
                expectedSha256: sha256.convert(socketMode).toString(),
                base64Bytes: base64Encode(socketMode),
              ),
            ),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected socket mode with OS id $osId to be rejected',
          );
        }

        expect(await store.listStagedIds(), isEmpty);
      },
    );

    test('rejects traversal stagedId on load and delete', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      await expectLater(
        store.loadArtifact('../escape'),
        throwsA(isA<ValidationError>()),
      );
      await expectLater(
        store.delete('../escape'),
        throwsA(isA<ValidationError>()),
      );
    });

    test('fails closed when .meta.json sidecar is missing on load', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildSampleAixZip(id: 'demo.missing-meta');
      final digest = sha256.convert(bytes).toString();
      final response = await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.missing-meta',
          expectedSha256: digest,
          base64Bytes: base64Encode(bytes),
        ),
      );

      final metadataFile = File(
        '${tempDirectory.path}${Platform.pathSeparator}${response.stagedId}.meta.json',
      );
      expect(await metadataFile.exists(), isTrue);
      await metadataFile.delete();

      await expectLater(
        store.loadArtifact(response.stagedId),
        throwsA(
          isA<ValidationError>().having(
            (error) => error.message,
            'message',
            'Staged artifact metadata for "${response.stagedId}" is missing.',
          ),
        ),
      );
    });

    test('preserves existing .meta.json when re-stage fails writing artifact', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildSampleAixZip(id: 'demo.restage-preserve');
      final digest = sha256.convert(bytes).toString();
      final request = StageArtifactRequest(
        ecosystem: 'aidoku',
        artifactId: 'demo.restage-preserve',
        expectedSha256: digest,
        base64Bytes: base64Encode(bytes),
      );
      final staged = await store.stage(request);
      final artifactPath =
          '${tempDirectory.path}${Platform.pathSeparator}${staged.stagedId}.bin';
      final metadataFile = File(
        '${tempDirectory.path}${Platform.pathSeparator}${staged.stagedId}.meta.json',
      );
      expect(await metadataFile.exists(), isTrue);

      var binTypeChecks = 0;
      await IOOverrides.runZoned(
        () async {
          await expectLater(
            store.stage(request),
            throwsA(isA<ForbiddenError>()),
          );
        },
        fseGetType: (String entityPath, bool followLinks) async {
          if (entityPath == artifactPath) {
            binTypeChecks += 1;
            if (binTypeChecks >= 2) {
              return FileSystemEntityType.link;
            }
          }
          return FileSystemEntity.typeSync(
            entityPath,
            followLinks: followLinks,
          );
        },
      );

      expect(binTypeChecks, greaterThanOrEqualTo(2));
      expect(await metadataFile.exists(), isTrue);
      final reloaded = await store.loadArtifact(staged.stagedId);
      expect(reloaded.sha256, digest);
    });

    test('loadArtifact serializes with delete, rejects symlinks, and delete removes dangling symlinks', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildSampleAixZip(id: 'demo.lock-symlink');
      final digest = sha256.convert(bytes).toString();
      final staged = await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.lock-symlink',
          expectedSha256: digest,
          base64Bytes: base64Encode(bytes),
        ),
      );

      final raceResults = await Future.wait<Object>(<Future<Object>>[
        store
            .loadArtifact(staged.stagedId)
            .then<Object>((art) => art, onError: (Object error) => error),
        store
            .delete(staged.stagedId)
            .then<Object>((_) => 'deleted', onError: (Object error) => error),
      ]);
      expect(raceResults[1], 'deleted');
      expect(
        raceResults[0],
        anyOf(isA<StagedArtifact>(), isA<NotFoundError>()),
      );

      // Reject symlinked artifact path via IOOverrides so test runs reliably on Windows too.
      final symlinked = await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.symlink-load',
          expectedSha256: digest,
          base64Bytes: base64Encode(bytes),
        ),
      );
      final binPath =
          '${tempDirectory.path}${Platform.pathSeparator}${symlinked.stagedId}.bin';
      await IOOverrides.runZoned(
        () async {
          await expectLater(
            store.loadArtifact(symlinked.stagedId),
            throwsA(isA<ForbiddenError>()),
          );
        },
        fseGetType: (String entityPath, bool followLinks) async {
          if (entityPath == binPath && !followLinks) {
            return FileSystemEntityType.link;
          }
          return FileSystemEntity.typeSync(
            entityPath,
            followLinks: followLinks,
          );
        },
      );

      // Delete dangling symlink without following it.
      const danglingId = 'aidoku_dangling_0123456789ab';
      final danglingPath =
          '${tempDirectory.path}${Platform.pathSeparator}$danglingId.bin';
      var createdLink = false;
      try {
        await Link(danglingPath).create(
          '${tempDirectory.path}${Platform.pathSeparator}nonexistent.bin',
        );
        createdLink = true;
      } on FileSystemException {
        // Windows without Developer Mode/elevation may disallow symlinks.
      }
      if (createdLink) {
        expect(
          await FileSystemEntity.type(danglingPath, followLinks: false),
          FileSystemEntityType.link,
        );
        await store.delete(danglingId);
        expect(
          await FileSystemEntity.type(danglingPath, followLinks: false),
          FileSystemEntityType.notFound,
        );
      }
    });
  });

  group('Tachi gating and JvmArtifactStaticScanner', () {
    test('fails closed when ALLOW_JVM_EXTENSIONS is false', () async {
      final store = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final cleanJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'com/example/CleanSource.class',
          data: Uint8List.fromList(utf8.encode('java/lang/Object')),
        ),
      ]);
      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'tachi',
            artifactId: 'com.example.clean',
            expectedSha256: sha256.convert(cleanJar).toString(),
            base64Bytes: base64Encode(cleanJar),
          ),
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(await store.listStagedIds(), isEmpty);
    });

    test('blocks forbidden JVM/DEX APIs and permits benign bytecode', () async {
      final store = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: true,
      );

      for (final entryCase in const <(String, String)>[
        ('classes/Evil.class', 'java/lang/ProcessBuilder'),
        ('classes/Evil.class', 'java/lang/Runtime'),
        ('classes.dex', 'Runtime.exec("id")'),
        ('classes/Evil.class', 'java/nio/file/Files'),
        ('classes.dex', 'Ljava/net/Socket;'),
        ('classes/Evil.class', 'java/net/ServerSocket'),
        ('classes.dex', 'java/lang/reflect/Method'),
      ]) {
        final (entryName, payload) = entryCase;
        final jar = buildCustomZip(<RawZipEntry>[
          RawZipEntry(
            name: entryName,
            data: Uint8List.fromList(utf8.encode(payload)),
          ),
        ]);
        await expectLater(
          store.stage(
            StageArtifactRequest(
              ecosystem: 'tachi',
              artifactId: 'evil.ext',
              expectedSha256: sha256.convert(jar).toString(),
              base64Bytes: base64Encode(jar),
            ),
          ),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected "$payload" in "$entryName" to be rejected',
        );
      }

      final benignJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'com/example/SafeManga.class',
          data: Uint8List.fromList(
            utf8.encode('java/lang/Object execute executor execution'),
          ),
        ),
      ]);
      final response = await store.stage(
        StageArtifactRequest(
          ecosystem: 'tachi',
          artifactId: 'com.example.safe',
          expectedSha256: sha256.convert(benignJar).toString(),
          base64Bytes: base64Encode(benignJar),
        ),
      );
      expect(response.stagedId, contains('tachi_com.example.safe_'));
      expect(await store.purgeAll(), greaterThan(0));
      expect(await store.listStagedIds(), isEmpty);
    });

    test('enforces cumulative entry and byte quotas across nested JARs', () {
      final scanner = JvmArtifactStaticScanner(
        maxEntries: 3,
        maxUncompressedBytes: 64,
      );
      final innerJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'inner/A.class',
          data: Uint8List.fromList(utf8.encode('java/lang/Object')),
        ),
        RawZipEntry(
          name: 'inner/B.class',
          data: Uint8List.fromList(utf8.encode('java/lang/Object')),
        ),
        RawZipEntry(
          name: 'inner/C.class',
          data: Uint8List.fromList(utf8.encode('java/lang/Object')),
        ),
      ]);
      final outerEntryQuotaJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(name: 'libs/inner.jar', data: innerJar),
      ]);
      expect(
        () => scanner.scanZipBytes(outerEntryQuotaJar),
        throwsA(isA<ValidationError>()),
      );

      final byteScanner = JvmArtifactStaticScanner(
        maxEntries: 20,
        maxUncompressedBytes: 400,
      );
      final innerBig = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'inner/Large.class',
          data: Uint8List.fromList(List<int>.filled(300, 0x41)),
        ),
      ]);
      final outerBigJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(name: 'libs/inner.jar', data: innerBig),
      ]);
      expect(
        () => byteScanner.scanZipBytes(outerBigJar),
        throwsA(isA<ValidationError>()),
      );
    });

    test('detects System.load in compiled .class constant pool and .dex method table without false positives', () {
      const scanner = JvmArtifactStaticScanner();

      final evilClassJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'com/example/Loader.class',
          data: _buildMinimalClassFile(
            className: 'java/lang/System',
            methodName: 'load',
            descriptor: '(Ljava/lang/String;)V',
          ),
        ),
      ]);
      expect(
        scanner.scanZipBytes(evilClassJar).map((f) => f.token),
        contains(JvmArtifactStaticScanner.systemLoadFindingToken),
      );

      final benignClassJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'com/example/Benign.class',
          data: _buildMinimalClassFile(
            className: 'java/lang/System',
            methodName: 'currentTimeMillis',
            descriptor: '()J',
            extraUtf8: const <String>['load', 'loadConfig'],
          ),
        ),
      ]);
      expect(scanner.scanZipBytes(benignClassJar), isEmpty);

      final evilDexJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'classes.dex',
          data: _buildMinimalDexFile(
            classDescriptor: 'Ljava/lang/System;',
            methodName: 'load',
          ),
        ),
      ]);
      expect(
        scanner.scanZipBytes(evilDexJar).map((f) => f.token),
        contains(JvmArtifactStaticScanner.systemLoadFindingToken),
      );

      final benignDexJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'classes.dex',
          data: _buildMinimalDexFile(
            classDescriptor: 'Ljava/lang/System;',
            methodName: 'currentTimeMillis',
            extraStrings: const <String>['load'],
          ),
        ),
      ]);
      expect(scanner.scanZipBytes(benignDexJar), isEmpty);
    });

    test('rejects crafted large-string .dex in linear time and still flags System.load', () {
      const scanner = JvmArtifactStaticScanner();
      final hugeString = 'A' * 65536;

      final craftedBenignDex = _buildCraftedRepeatedStringDex(
        strings: <String>[hugeString],
        typeStringIndices: const <int>[0],
        methodSpecs: List<(int, int)>.filled(25000, (0, 0)),
      );
      final benignJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(name: 'classes.dex', data: craftedBenignDex),
      ]);
      expect(scanner.scanZipBytes(benignJar), isEmpty);

      final craftedEvilDex = _buildCraftedRepeatedStringDex(
        strings: <String>[hugeString, 'Ljava/lang/System;', 'load'],
        typeStringIndices: const <int>[0, 1],
        methodSpecs: <(int, int)>[
          ...List<(int, int)>.filled(5000, (0, 0)),
          (1, 2),
        ],
      );
      final evilJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(name: 'classes.dex', data: craftedEvilDex),
      ]);
      expect(
        scanner.scanZipBytes(evilJar).map((finding) => finding.token),
        contains(JvmArtifactStaticScanner.systemLoadFindingToken),
      );
    });
  });
}

Uint8List _buildMinimalClassFile({
  required String className,
  required String methodName,
  required String descriptor,
  List<String> extraUtf8 = const <String>[],
}) {
  final out = BytesBuilder(copy: false);
  void writeU1(int v) => out.addByte(v & 0xFF);
  void writeU2(int v) => out.add(<int>[(v >> 8) & 0xFF, v & 0xFF]);
  void writeU4(int v) => out.add(<int>[
    (v >> 24) & 0xFF,
    (v >> 16) & 0xFF,
    (v >> 8) & 0xFF,
    v & 0xFF,
  ]);
  void writeUtf8(String value) {
    final encoded = utf8.encode(value);
    writeU1(1);
    writeU2(encoded.length);
    out.add(encoded);
  }

  // Constant pool:
  // 1: Utf8 className, 2: Class(1), 3: Utf8 methodName, 4: Utf8 descriptor,
  // 5: NameAndType(3, 4), 6: Methodref(2, 5), 7..: extra Utf8 entries.
  final cpCount = 7 + extraUtf8.length;
  writeU4(0xCAFEBABE);
  writeU2(0); // minor
  writeU2(55); // major
  writeU2(cpCount);
  writeUtf8(className);
  writeU1(7);
  writeU2(1);
  writeUtf8(methodName);
  writeUtf8(descriptor);
  writeU1(12);
  writeU2(3);
  writeU2(4);
  writeU1(10);
  writeU2(2);
  writeU2(5);
  for (final value in extraUtf8) {
    writeUtf8(value);
  }
  return out.takeBytes();
}

Uint8List _buildMinimalDexFile({
  required String classDescriptor,
  required String methodName,
  List<String> extraStrings = const <String>[],
}) {
  final strings = <String>[classDescriptor, methodName, ...extraStrings];
  const headerSize = 112;
  const stringIdsOff = headerSize;
  final typeIdsOff = stringIdsOff + strings.length * 4;
  final methodIdsOff = typeIdsOff + 4;
  final dataOff = methodIdsOff + 8;

  final stringData = BytesBuilder(copy: false);
  final stringOffsets = <int>[];
  for (final value in strings) {
    stringOffsets.add(dataOff + stringData.length);
    final encoded = utf8.encode(value);
    stringData
      ..addByte(encoded.length)
      ..add(encoded)
      ..addByte(0);
  }
  final dataBytes = stringData.takeBytes();
  final totalSize = dataOff + dataBytes.length;
  final bytes = Uint8List(totalSize);
  final view = ByteData.sublistView(bytes);
  // Magic: dex\n035\0
  bytes.setRange(0, 8, const <int>[
    0x64,
    0x65,
    0x78,
    0x0A,
    0x30,
    0x33,
    0x35,
    0x00,
  ]);
  view
    ..setUint32(32, totalSize, Endian.little)
    ..setUint32(56, strings.length, Endian.little)
    ..setUint32(60, stringIdsOff, Endian.little)
    ..setUint32(64, 1, Endian.little)
    ..setUint32(68, typeIdsOff, Endian.little)
    ..setUint32(88, 1, Endian.little)
    ..setUint32(92, methodIdsOff, Endian.little);
  for (var i = 0; i < stringOffsets.length; i++) {
    view.setUint32(stringIdsOff + i * 4, stringOffsets[i], Endian.little);
  }
  view
    ..setUint32(typeIdsOff, 0, Endian.little) // type[0] -> classDescriptor
    ..setUint16(methodIdsOff, 0, Endian.little) // class_idx = 0
    ..setUint16(methodIdsOff + 2, 0, Endian.little) // proto_idx = 0
    ..setUint32(
      methodIdsOff + 4,
      1,
      Endian.little,
    ); // name_idx = 1 (methodName)
  bytes.setRange(dataOff, totalSize, dataBytes);
  return bytes;
}

Uint8List _buildCraftedRepeatedStringDex({
  required List<String> strings,
  required List<int> typeStringIndices,
  required List<(int classIndex, int nameIndex)> methodSpecs,
}) {
  const headerSize = 112;
  const stringIdsOff = headerSize;
  final typeIdsOff = stringIdsOff + strings.length * 4;
  final methodIdsOff = typeIdsOff + typeStringIndices.length * 4;
  final dataOff = methodIdsOff + methodSpecs.length * 8;

  final stringData = BytesBuilder(copy: false);
  final stringOffsets = <int>[];
  for (final value in strings) {
    stringOffsets.add(dataOff + stringData.length);
    final encoded = utf8.encode(value);
    var remaining = encoded.length;
    do {
      var chunk = remaining & 0x7F;
      remaining >>= 7;
      if (remaining != 0) {
        chunk |= 0x80;
      }
      stringData.addByte(chunk);
    } while (remaining != 0);
    stringData
      ..add(encoded)
      ..addByte(0);
  }
  final dataBytes = stringData.takeBytes();
  final totalSize = dataOff + dataBytes.length;
  final bytes = Uint8List(totalSize);
  final view = ByteData.sublistView(bytes);
  bytes.setRange(0, 8, const <int>[
    0x64,
    0x65,
    0x78,
    0x0A,
    0x30,
    0x33,
    0x35,
    0x00,
  ]);
  view
    ..setUint32(32, totalSize, Endian.little)
    ..setUint32(56, strings.length, Endian.little)
    ..setUint32(60, stringIdsOff, Endian.little)
    ..setUint32(64, typeStringIndices.length, Endian.little)
    ..setUint32(68, typeIdsOff, Endian.little)
    ..setUint32(88, methodSpecs.length, Endian.little)
    ..setUint32(92, methodIdsOff, Endian.little);
  for (var i = 0; i < stringOffsets.length; i++) {
    view.setUint32(stringIdsOff + i * 4, stringOffsets[i], Endian.little);
  }
  for (var i = 0; i < typeStringIndices.length; i++) {
    view.setUint32(typeIdsOff + i * 4, typeStringIndices[i], Endian.little);
  }
  for (var i = 0; i < methodSpecs.length; i++) {
    final (classIndex, nameIndex) = methodSpecs[i];
    final entryOff = methodIdsOff + i * 8;
    view
      ..setUint16(entryOff, classIndex, Endian.little)
      ..setUint16(entryOff + 2, 0, Endian.little)
      ..setUint32(entryOff + 4, nameIndex, Endian.little);
  }
  bytes.setRange(dataOff, totalSize, dataBytes);
  return bytes;
}
