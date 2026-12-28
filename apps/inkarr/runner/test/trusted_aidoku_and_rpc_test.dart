import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr_runner/inkarr_runner.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:unisource/tachi.dart';
import 'package:unisource/unisource.dart';

import 'test_support.dart';
import 'test_zip_builder.dart';

final class _SpyUnisourceLoader extends UnisourceLoader {
  _SpyUnisourceLoader(this.ecosystem, {this.catalogEntries = const []});

  @override
  final String ecosystem;

  final List<UnisourceCatalogEntry> catalogEntries;
  int openArtifactCalls = 0;

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async => catalogEntries;

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) async => SourceSuccess<Uint8List>(Uint8List(0));

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    openArtifactCalls += 1;
    return const SourceSuccess<List<UnisourceSession>>(<UnisourceSession>[]);
  }
}

final class _FakeTachiHostRuntime implements TachiHostRuntime {
  _FakeTachiHostRuntime({required this.responsesByUrl});

  final Map<String, Object?> responsesByUrl;

  @override
  TachiArtifactPolicy get policy => const TachiArtifactPolicy();

  int runtimeCalls = 0;

  @override
  TachiFetch get fetch => (Uri uri) async {
    final payload = responsesByUrl[uri.toString()];
    if (payload == null) {
      throw UpstreamError('Unexpected Tachi fetch: $uri');
    }
    return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  };

  @override
  SourceOutcome<TachiRuntime> runtime() {
    runtimeCalls += 1;
    return const SourceFailed<TachiRuntime>(
      RuntimeUnavailableFailure('fake-tachi-runtime-invoked'),
    );
  }
}

final class _FakePublicHttpClient extends http.BaseClient
    implements PublicHttpClient {
  _FakePublicHttpClient(this._handler);

  @override
  Future<InternetAddress> resolvePublicAddress(Uri url) =>
      throw StateError('Fake client cannot authorize native connections.');

  @override
  Future<List<InternetAddress>> resolvePublicAddresses(Uri url) =>
      throw StateError('Fake client cannot authorize native connections.');

  final Future<http.Response> Function(http.BaseRequest request) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _handler(request);
    return http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }

  @override
  Set<String>? get allowedHosts => null;

  @override
  bool get exactHostOnly => false;

  @override
  bool get httpsOnly => false;

  @override
  int get maxRedirects => 0;

  @override
  int get maxResponseBytes => 1024 * 1024;

  @override
  Duration get timeout => const Duration(seconds: 5);
}

final class _FakeUnisourceSession implements UnisourceSession {
  _FakeUnisourceSession({
    required this.identity,
    this.browseError,
    this.closeError,
    this.browseStarted,
    this.browseGate,
    this.extraHits = const <SearchHit>[],
    this.browseNextCursor = '2',
    this.searchExtraHits = const <SearchHit>[],
  });

  @override
  final SourceIdentity identity;

  final Object? browseError;
  final Object? closeError;
  final Completer<void>? browseStarted;
  final Future<void>? browseGate;
  final List<SearchHit> extraHits;
  final String? browseNextCursor;
  final List<SearchHit> searchExtraHits;

  @override
  final String displayName = 'Fake Manga Source';

  @override
  final Set<ContentKind> contentKinds = const <ContentKind>{ContentKind.manga};

  @override
  final SourceCapabilities capabilities = SourceCapabilities(
    operations: const <SourceOperation>{
      SourceOperation.browse,
      SourceOperation.search,
      SourceOperation.mangaDetails,
      SourceOperation.chapterList,
      SourceOperation.chapterPages,
    },
    apiFamilies: const <String>{'aidoku-wasm'},
  );

  @override
  final String settingsRevision = 'rev-1';

  @override
  final String? language = 'en';

  bool closed = false;

  @override
  Future<SourceOutcome<SearchPage>> browse(
    BrowseRequest request, {
    CancellationToken? cancel,
  }) async {
    browseStarted?.complete();
    if (browseGate != null) {
      await browseGate;
    }
    final error = browseError;
    if (error != null) {
      throw error;
    }
    return SourceSuccess<SearchPage>(
      SearchPage(
        hits: <SearchHit>[
          SearchHit(
            ref: NativeMangaRef(
              source: identity,
              mangaId: 'manga-1',
              settingsRevision: settingsRevision,
              context: const <String, Object?>{
                'url': 'https://source.example.com/manga-1',
              },
            ),
            title: 'Sample Work',
            coverUrl: 'https://cdn.example.com/cover.png',
            authors: const <String>['Author One'],
          ),
          ...extraHits,
        ],
        nextCursor: browseNextCursor,
      ),
    );
  }

  @override
  Future<SourceOutcome<SearchPage>> search(
    SearchRequest request, {
    CancellationToken? cancel,
  }) async {
    return SourceSuccess<SearchPage>(
      SearchPage(
        hits: <SearchHit>[
          SearchHit(
            ref: NativeMangaRef(
              source: identity,
              mangaId: 'manga-search',
              settingsRevision: settingsRevision,
            ),
            title: 'Found: ${request.query}',
            authors: const <String>['Creator'],
          ),
          ...searchExtraHits,
        ],
      ),
    );
  }

  @override
  Future<SourceOutcome<List<CatalogListing>>> fetchListings({
    CancellationToken? cancel,
  }) async => const SourceSuccess<List<CatalogListing>>(<CatalogListing>[]);

  @override
  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({
    CancellationToken? cancel,
  }) async => const SourceSuccess<List<SourceFilterDescriptor>>(
    <SourceFilterDescriptor>[],
  );

  @override
  Future<SourceOutcome<ItemSnapshot>> fetchItem(
    ItemRef ref, {
    CancellationToken? cancel,
  }) async {
    return SourceSuccess<ItemSnapshot>(
      ItemSnapshot(
        ref: ref,
        metadata: const ItemMetadata(
          title: 'Sample Work',
          authors: <String>['Author One'],
          artists: <String>['Artist One', 'Author One'],
          description: 'Description text',
          tags: <String>['sci-fi'],
          contentRating: ContentRatingLevel.safe,
          url: 'https://source.example.com/manga-1',
          coverUrl: 'https://cdn.example.com/cover.png',
        ),
        units: <ContentUnit>[
          ContentUnit(
            unitId: 'ch-1',
            sourceOrder: 0,
            title: 'Chapter 1',
            unitNumber: 1,
            volumeNumber: 1,
            creators: const <String>['Group A'],
            language: 'en',
            dateUploaded: DateTime.utc(2026, 1, 2),
            url: 'https://source.example.com/manga-1/ch-1',
          ),
        ],
      ),
    );
  }

  @override
  Future<SourceOutcome<UnitContent>> fetchUnitContent(
    ItemRef item,
    ContentUnit unit, {
    CancellationToken? cancel,
  }) async {
    return SourceSuccess<UnitContent>(
      PageListContent(
        pages: <ChapterPage>[
          const ChapterPage(
            index: 0,
            imageUrl: 'https://cdn.example.com/page-0.png',
            headers: <String, String>{'referer': 'https://source.example.com'},
          ),
          ChapterPage(
            index: 1,
            base64Data: base64Encode(const <int>[0x89, 0x50, 0x4E, 0x47]),
          ),
        ],
      ),
    );
  }

  @override
  Future<void> close() async {
    closed = true;
    final error = closeError;
    if (error != null) {
      throw error;
    }
  }
}

void main() {
  const runnerToken = 'super-secret-runner-token-xyz';
  late Directory tempDirectory;

  setUp(() {
    tempDirectory = createPackageTestTempDir('inkarr_rpc_');
  });

  group('TrustedAidokuLoader and GatedTachiLoader', () {
    test(
      'blocks untrusted and changed SHA-256 digests before openArtifact',
      () async {
        final spy = _SpyUnisourceLoader('aidoku');
        final gate = DigestPinnedTrustGate();
        final loader = TrustedAidokuLoader(inner: spy, trust: gate);

        final originalBytes = buildSampleAixZip(id: 'example.aidoku');
        final alteredBytes = buildSampleAixZip(id: 'example.tampered');
        final repoUri = Uri.parse('https://repo.example.com/index.min.json');
        final entry = UnisourceCatalogEntry(
          id: 'example.aidoku',
          name: 'Example',
          ecosystem: 'aidoku',
          version: 'v1',
          cacheKey: 'aidoku:example.aidoku:1',
          repositoryUrl: repoUri.toString(),
        );

        final firstSeen = await loader.openArtifact(
          entry,
          originalBytes,
          SettingsSnapshot(),
        );
        expect(firstSeen.failureOrNull, isA<TrustFailure>());
        expect(
          (firstSeen.failureOrNull! as TrustFailure).reason,
          equals(TrustFailureReason.firstSeen),
        );
        expect(spy.openArtifactCalls, equals(0));

        final originalDigest = sha256.convert(originalBytes).toString();
        gate.approve('aidoku', repoUri, originalDigest);

        final changed = await loader.openArtifact(
          entry,
          alteredBytes,
          SettingsSnapshot(),
        );
        expect(changed.failureOrNull, isA<TrustFailure>());
        expect(
          (changed.failureOrNull! as TrustFailure).reason,
          equals(TrustFailureReason.changed),
        );
        expect(spy.openArtifactCalls, equals(0));

        final approved = await loader.openArtifact(
          entry,
          originalBytes,
          SettingsSnapshot(),
        );
        expect(approved.isSuccess, isTrue);
        expect(spy.openArtifactCalls, equals(1));

        gate.revoke('aidoku', repoUri, originalDigest);
        final revoked = await loader.openArtifact(
          entry,
          originalBytes,
          SettingsSnapshot(),
        );
        expect(revoked.failureOrNull, isA<TrustFailure>());
        expect(spy.openArtifactCalls, equals(1));
      },
    );

    test(
      'GatedTachiLoader fails closed when disabled and scans when enabled',
      () async {
        final spy = _SpyUnisourceLoader('tachi');
        final disabledLoader = GatedTachiLoader(
          inner: spy,
          allowJvmExtensions: false,
        );
        final entry = UnisourceCatalogEntry(
          id: 'com.example.ext',
          name: 'Example',
          ecosystem: 'tachi',
          version: 'v1.0',
          cacheKey: 'tachi:com.example.ext:1:jar',
        );
        final evilJar = buildCustomZip(<RawZipEntry>[
          RawZipEntry(
            name: 'com/example/Bad.class',
            data: Uint8List.fromList(utf8.encode('java/lang/ProcessBuilder')),
          ),
        ]);

        expect(
          () => disabledLoader.fetchCatalogs(const <String>[
            'https://repo.example.com',
          ]),
          throwsA(isA<ForbiddenError>()),
        );
        expect(
          () => disabledLoader.openArtifact(entry, evilJar, SettingsSnapshot()),
          throwsA(isA<ForbiddenError>()),
        );
        expect(spy.openArtifactCalls, equals(0));

        final enabledLoader = GatedTachiLoader(
          inner: spy,
          allowJvmExtensions: true,
        );
        expect(
          () => enabledLoader.openArtifact(entry, evilJar, SettingsSnapshot()),
          throwsA(isA<ForbiddenError>()),
        );
        expect(spy.openArtifactCalls, equals(0));
      },
    );

    test(
      'GatedTachiLoader attaches resolved downloadUrl when missing',
      () async {
        final rawEntry = UnisourceCatalogEntry(
          id: 'com.example.ext',
          name: 'Example',
          ecosystem: 'tachi',
          version: 'v1.0.0',
          cacheKey: 'tachi:com.example.ext:1:jar',
          repositoryUrl: 'https://repo.example.com/repo',
          apiFamily: 'jar',
          extra: const <String, Object?>{
            'versionCode': 1,
            'artifactKind': 'jar',
          },
        );
        final spy = _SpyUnisourceLoader(
          'tachi',
          catalogEntries: <UnisourceCatalogEntry>[rawEntry],
        );
        final loader = GatedTachiLoader(
          inner: spy,
          allowJvmExtensions: true,
          resolveDownloadUrl: (entry) =>
              'https://repo.example.com/repo/jar/${entry.id}-v1.0.0.jar',
        );
        final entries = await loader.fetchCatalogs(const <String>[
          'https://repo.example.com/repo',
        ]);
        expect(
          entries.single.extra['downloadUrl'],
          equals(
            'https://repo.example.com/repo/jar/com.example.ext-v1.0.0.jar',
          ),
        );
      },
    );
  });

  group('InkarrUnisourceHost security and multi-ecosystem resolution', () {
    test(
      'publicClient blocks internal and single-label hosts before DNS lookup',
      () async {
        final dnsLookups = <String>[];
        final innerClient = PublicHttpClient(
          maxRedirects: 0,
          dnsLookup: (host) async {
            dnsLookups.add(host);
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          },
        );
        addTearDown(innerClient.close);

        final host = InkarrUnisourceHost(
          cacheRootDirectory: tempDirectory,
          publicClient: innerClient,
        );
        addTearDown(host.close);

        for (final blockedUrl in const <String>[
          'http://prowlarr/api',
          'https://svc.internal/x',
          'https://router.local/y',
          'http://localhost/status',
          'https://nas.home.arpa/feed',
        ]) {
          await expectLater(
            host.publicClient.get(Uri.parse(blockedUrl)),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected $blockedUrl to be blocked pre-DNS',
          );
        }
        expect(dnsLookups, isEmpty);
      },
    );

    test(
      'emits exact Tachi downloadUrl and resolves cached tachi descriptor',
      () async {
        final fingerprint = 'a' * 64;
        const repoBase = 'https://repo.example.com/repo';
        final tachiRuntime = _FakeTachiHostRuntime(
          responsesByUrl: <String, Object?>{
            '$repoBase/repo.json': <String, Object?>{
              'meta': <String, Object?>{
                'name': 'Demo Repo',
                'signingKeyFingerprint': fingerprint,
              },
            },
            '$repoBase/index.json': <Object?>[
              <String, Object?>{
                'packageName': 'com.example.jar',
                'name': 'Jar Source',
                'versionName': '1.2.3',
                'versionCode': '12',
                'extensionLib': '1.6',
                'resources': <String, Object?>{
                  'jarUrl': 'jar/demo-v1.2.3.jar',
                  'apkUrl': 'apk/demo-v1.2.3.apk',
                },
                'sources': <Object?>[
                  <String, Object?>{
                    'id': '1001',
                    'name': 'Jar Source',
                    'language': 'en',
                  },
                ],
              },
              <String, Object?>{
                'packageName': 'com.example.apk',
                'name': 'Apk Source',
                'versionName': '2.0.0',
                'versionCode': '20',
                'extensionLib': '1.6',
                'resources': <String, Object?>{'apkUrl': 'apk/only-v2.0.0.apk'},
                'sources': <Object?>[
                  <String, Object?>{
                    'id': '1002',
                    'name': 'Apk Source',
                    'language': 'en',
                  },
                ],
              },
            ],
          },
        );
        final trustGate = DigestPinnedTrustGate()
          ..approve('tachi', Uri.parse(repoBase), fingerprint);
        final stageStore = ArtifactStageStore(
          stageDirectory: tempDirectory,
          allowJvmExtensions: true,
        );
        final host = InkarrUnisourceHost(
          cacheRootDirectory: tempDirectory,
          trustGate: trustGate,
          allowJvmExtensions: true,
          stageStore: stageStore,
          tachiHostRuntime: tachiRuntime,
        );
        addTearDown(host.close);

        final entries = await host.fetchCatalog(
          ecosystem: 'tachi',
          repositoryUrl: '$repoBase/index.json',
        );
        expect(entries, hasLength(2));
        expect(
          entries[0]['downloadUrl'],
          equals('$repoBase/jar/demo-v1.2.3.jar'),
        );
        expect(entries[0]['apiFamily'], equals('jar'));
        expect(
          entries[1]['downloadUrl'],
          equals('$repoBase/apk/only-v2.0.0.apk'),
        );
        expect(entries[1]['apiFamily'], equals('apk'));

        final cleanJar = buildCustomZip(<RawZipEntry>[
          RawZipEntry(
            name: 'com/example/Safe.class',
            data: Uint8List.fromList(utf8.encode('java/lang/Object')),
          ),
        ]);
        final staged = await stageStore.stage(
          StageArtifactRequest(
            ecosystem: 'tachi',
            artifactId: 'com.example.jar',
            expectedSha256: sha256.convert(cleanJar).toString(),
            base64Bytes: base64Encode(cleanJar),
          ),
        );

        await expectLater(
          host.resolveSession(staged.stagedId),
          throwsA(
            isA<ServiceUnavailableError>().having(
              (error) => error.message,
              'message',
              'fake-tachi-runtime-invoked',
            ),
          ),
        );
        expect(tachiRuntime.runtimeCalls, equals(1));
      },
    );

    test('resolveSession invokes paperback and mangayomi loaders instead of hard 503', () async {
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        allowJvmExtensions: false,
        stageStore: stageStore,
      );
      addTearDown(host.close);

      final pbBytes = Uint8List.fromList(utf8.encode('console.log("hi");'));
      final pbStaged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'paperback',
          artifactId: 'demo.paperback',
          expectedSha256: sha256.convert(pbBytes).toString(),
          base64Bytes: base64Encode(pbBytes),
        ),
      );
      await expectLater(
        host.resolveSession(pbStaged.stagedId),
        throwsA(isA<ValidationError>()),
      );

      final myBytes = Uint8List.fromList(
        utf8.encode('class DefaultExtension {}'),
      );
      final myStaged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'mangayomi',
          artifactId: 'demo.mangayomi',
          expectedSha256: sha256.convert(myBytes).toString(),
          base64Bytes: base64Encode(myBytes),
        ),
      );
      await expectLater(
        host.resolveSession(myStaged.stagedId),
        throwsA(isA<UnsupportedMediaTypeError>()),
      );
    });

    test('derives safe external IDs for Paperback repo#sourceId entries and resolves back', () async {
      const repoBase = 'https://repo.example.com/pb/';
      const sourceId = 'MangaDex';
      const originalId = '$repoBase#$sourceId';
      final versioningJson = jsonEncode(<String, Object?>{
        'builtWith': <String, Object?>{'types': '1.0.0-alpha.47'},
        'sources': <Object?>[
          <String, Object?>{
            'id': sourceId,
            'name': 'MangaDex',
            'version': '1.0.0',
            'contentRating': 'SAFE',
            'language': 'en',
          },
        ],
      });
      final fakeClient = _FakePublicHttpClient((request) async {
        expect(request.url.toString(), equals('${repoBase}versioning.json'));
        return http.Response(
          versioningJson,
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });
      final trustGate = DigestPinnedTrustGate();
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        publicClient: fakeClient,
        trustGate: trustGate,
        allowJvmExtensions: false,
        stageStore: stageStore,
      );
      addTearDown(host.close);

      final entries = await host.fetchCatalog(
        ecosystem: 'paperback',
        repositoryUrl: repoBase,
      );
      expect(entries, hasLength(1));
      final safeId = entries.single['id']! as String;
      expect(safeId, isNot(equals(originalId)));
      expect(validateSafeIdentifier(safeId, fieldName: 'id'), equals(safeId));
      final expectedSuffix = sha256
          .convert(utf8.encode(originalId))
          .toString()
          .substring(0, 12);
      expect(safeId, equals('${sourceId}_$expectedSuffix'));

      final pbBytes = Uint8List.fromList(utf8.encode('var source = {};'));
      final digest = sha256.convert(pbBytes).toString();
      final stageRequest = StageArtifactRequest(
        ecosystem: 'paperback',
        artifactId: safeId,
        expectedSha256: digest,
        base64Bytes: base64Encode(pbBytes),
      );
      final staged = await stageStore.stage(stageRequest);
      host.recordStagedApproval(staged.stagedId, stageRequest, staged.sha256);

      expect(
        await trustGate.check('paperback', Uri.parse(originalId), digest),
        isNull,
      );

      // Resolving the session must find the original cached entry (passing
      // trust & admission checks rather than failing with trust_denied or
      // missing bundle metadata).
      try {
        final session = await host.resolveSession(staged.stagedId);
        await session.close();
      } on DomainError catch (error) {
        expect(error.code, isNot(equals('trust_denied')));
      }

      host.revokeStagedApproval(staged.stagedId);
      expect(
        await trustGate.check('paperback', Uri.parse(originalId), digest),
        isA<TrustFailure>(),
      );
    });

    test('sanitizes non-alphanumeric, .., and overly long sourceIds deterministically', () async {
      const repoBase = 'https://repo.example.com/pb/';
      final longSourceId = 'a' * 120;
      final versioningJson = jsonEncode(<String, Object?>{
        'builtWith': <String, Object?>{'types': '1.0.0-alpha.47'},
        'sources': <Object?>[
          <String, Object?>{'id': '___..bad!id', 'version': '1.0.0'},
          <String, Object?>{'id': '!!!', 'version': '1.0.0'},
          <String, Object?>{'id': longSourceId, 'version': '1.0.0'},
        ],
      });
      final fakeClient = _FakePublicHttpClient(
        (_) async => http.Response(versioningJson, 200),
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        publicClient: fakeClient,
      );
      addTearDown(host.close);

      final entries = await host.fetchCatalog(
        ecosystem: 'paperback',
        repositoryUrl: repoBase,
      );
      expect(entries, hasLength(3));
      for (final entry in entries) {
        final safeId = entry['id']! as String;
        expect(validateSafeIdentifier(safeId, fieldName: 'id'), equals(safeId));
        expect(safeId.length, lessThanOrEqualTo(128));
      }
      final fallbackId = entries[1]['id']! as String;
      expect(fallbackId, startsWith('ext_'));
      final longId = entries[2]['id']! as String;
      expect(longId.length, equals(92 + 1 + 12));
    });

    test('hash-truncates 106-128 char catalog entry IDs and rejects .. or leading dot', () async {
      const repoUrl = 'https://repo.example.com/aidoku/index.min.json';
      final id106 = 'x' * 106;
      final id128 = 'y' * 128;
      final indexJson = jsonEncode(<String, Object?>{
        'sources': <Object?>[
          <String, Object?>{
            'id': id106,
            'name': 'ID 106',
            'version': 1,
            'languages': const <String>['en'],
            'iconURL': 'https://repo.example.com/aidoku/id106.png',
            'downloadURL': 'https://repo.example.com/aidoku/id106.aix',
          },
          <String, Object?>{
            'id': id128,
            'name': 'ID 128',
            'version': 1,
            'languages': const <String>['en'],
            'iconURL': 'https://repo.example.com/aidoku/id128.png',
            'downloadURL': 'https://repo.example.com/aidoku/id128.aix',
          },
          <String, Object?>{
            'id': 'foo..bar',
            'name': 'Double Dot',
            'version': 1,
            'languages': const <String>['en'],
            'iconURL': 'https://repo.example.com/aidoku/dotdot.png',
            'downloadURL': 'https://repo.example.com/aidoku/dotdot.aix',
          },
          <String, Object?>{
            'id': '.leading',
            'name': 'Leading Dot',
            'version': 1,
            'languages': const <String>['en'],
            'iconURL': 'https://repo.example.com/aidoku/leading.png',
            'downloadURL': 'https://repo.example.com/aidoku/leading.aix',
          },
        ],
      });
      final fakeClient = _FakePublicHttpClient(
        (_) async => http.Response(
          indexJson,
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        ),
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        publicClient: fakeClient,
      );
      addTearDown(host.close);

      final entries = await host.fetchCatalog(
        ecosystem: 'aidoku',
        repositoryUrl: repoUrl,
      );
      expect(entries, hasLength(4));
      for (final entry in entries) {
        final safeId = entry['id']! as String;
        expect(safeId.length, lessThanOrEqualTo(105));
        expect(safeId, isNot(contains('..')));
        expect(safeId, isNot(startsWith('.')));
        expect(validateSafeIdentifier(safeId, fieldName: 'id'), equals(safeId));
      }
      final id106Hash = sha256
          .convert(utf8.encode(id106))
          .toString()
          .substring(0, 12);
      final id128Hash = sha256
          .convert(utf8.encode(id128))
          .toString()
          .substring(0, 12);
      expect(entries[0]['id'], equals('${'x' * 92}_$id106Hash'));
      expect(entries[1]['id'], equals('${'y' * 92}_$id128Hash'));
    });

    test('recordStagedApproval approves and revokes fallback Paperback fragment trust key', () async {
      final trustGate = DigestPinnedTrustGate();
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        trustGate: trustGate,
        allowJvmExtensions: false,
        stageStore: stageStore,
      );
      addTearDown(host.close);

      final pbBytes = Uint8List.fromList(utf8.encode('var source = {};'));
      final digest = sha256.convert(pbBytes).toString();
      final stageRequest = StageArtifactRequest(
        ecosystem: 'paperback',
        artifactId: 'fallback.paperback',
        expectedSha256: digest,
        base64Bytes: base64Encode(pbBytes),
      );
      final staged = await stageStore.stage(stageRequest);
      host.recordStagedApproval(staged.stagedId, stageRequest, staged.sha256);

      final fallbackKey = Uri(fragment: 'fallback.paperback');
      expect(await trustGate.check('paperback', fallbackKey, digest), isNull);

      host.revokeStagedApproval(staged.stagedId);
      expect(
        await trustGate.check('paperback', fallbackKey, digest),
        isA<TrustFailure>(),
      );
    });
  });

  group('RunnerRpcServer', () {
    Future<shelf.Response> sendRequest(
      RunnerRpcServer server, {
      required String method,
      required String path,
      String? token = runnerToken,
      String? contentType = 'application/json',
      Object? body,
    }) {
      final headers = <String, String>{
        'x-runner-token': ?token,
        'content-type': ?contentType,
      };
      final rawBody = body == null
          ? null
          : (body is String ? body : jsonEncode(body));
      final request = shelf.Request(
        method,
        Uri.parse('http://runner.internal$path'),
        headers: headers,
        body: rawBody,
      );
      return Future<shelf.Response>.value(server.handler(request));
    }

    (
      RunnerRpcServer,
      InkarrUnisourceHost,
      ArtifactStageStore,
      OutboundHttpExecutor,
    )
    buildServer({
      bool allowJvmExtensions = false,
      http.Client? directClient,
      http.Client? proxyClient,
      DnsLookup? dnsLookup,
    }) {
      final httpExecutor = OutboundHttpExecutor(
        directClient: directClient,
        proxyClient: proxyClient,
        dnsLookup: dnsLookup,
      );
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: allowJvmExtensions,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        allowJvmExtensions: allowJvmExtensions,
        stageStore: stageStore,
      );
      final mediaFetcher = RunnerMediaFetcher(httpExecutor: httpExecutor);
      final server = RunnerRpcServer(
        runnerToken: runnerToken,
        stageStore: stageStore,
        unisourceHost: host,
        mediaFetcher: mediaFetcher,
      );
      return (server, host, stageStore, httpExecutor);
    }

    test(
      'serves unauthenticated /healthz with ecosystems and JVM flag',
      () async {
        final (server, host, _, executor) = buildServer();
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        final response = await sendRequest(
          server,
          method: 'GET',
          path: '/healthz',
          token: null,
          contentType: null,
        );
        expect(response.statusCode, equals(200));
        expect(response.headers['x-content-type-options'], equals('nosniff'));
        expect(response.headers['x-frame-options'], equals('DENY'));

        final payload =
            jsonDecode(await response.readAsString()) as Map<String, Object?>;
        expect(payload['status'], equals('ok'));
        expect(payload['allowJvmExtensions'], isFalse);
        expect(
          payload['ecosystems'],
          equals(<String>['aidoku', 'paperback', 'mangayomi', 'tachi']),
        );
      },
    );

    test(
      'enforces X-Runner-Token auth (401) and JSON Content-Type (415)',
      () async {
        final (server, host, _, executor) = buildServer();
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        for (final path in const <String>[
          '/rpc/v1/artifacts/stage',
          '/rpc/v1/catalogs/fetch',
          '/rpc/v1/sessions/browse',
          '/rpc/v1/sessions/search',
          '/rpc/v1/sessions/item',
          '/rpc/v1/sessions/pages',
          '/rpc/v1/media/fetch',
        ]) {
          final missing = await sendRequest(
            server,
            method: 'POST',
            path: path,
            token: null,
            body: const <String, Object?>{},
          );
          expect(
            missing.statusCode,
            equals(401),
            reason: 'Missing token on $path',
          );

          final wrong = await sendRequest(
            server,
            method: 'POST',
            path: path,
            token: 'wrong-token',
            body: const <String, Object?>{},
          );
          expect(wrong.statusCode, equals(401), reason: 'Wrong token on $path');

          final wrongBodyText = await wrong.readAsString();
          expect(wrongBodyText, isNot(contains(runnerToken)));
        }

        final nonJson = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/sessions/browse',
          contentType: 'text/plain',
          body: '{}',
        );
        expect(nonJson.statusCode, equals(415));
      },
    );

    test('stages, runs session browse/search/item/pages with base64Data, and deletes', () async {
      final (server, host, _, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.manga');
      final digest = sha256.convert(aixBytes).toString();
      final stageResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/artifacts/stage',
        body: StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.manga',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ).toJson(),
      );
      expect(stageResponse.statusCode, equals(200));
      final staged = StageArtifactResponse.fromJson(
        jsonDecode(await stageResponse.readAsString()) as Map<String, Object?>,
      );

      final fakeSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.manga',
          sourceId: 'demo.manga',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
      );
      host.registerSession(staged.stagedId, fakeSession);

      final browseResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
      );
      expect(browseResponse.statusCode, equals(200));
      final browseJson = jsonDecode(
        await browseResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(browseJson['hasMore'], isTrue);
      expect(browseJson['nextCursor'], equals('2'));
      final browseItems = browseJson['items']! as List<Object?>;
      final firstItem = FulfillmentCatalogItem.fromJson(
        browseItems.first! as Map<String, Object?>,
      );
      expect(firstItem.externalId, equals('manga-1'));
      expect(firstItem.title, equals('Sample Work'));

      final searchResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/search',
        body: <String, Object?>{'stagedId': staged.stagedId, 'query': 'dune'},
      );
      expect(searchResponse.statusCode, equals(200));
      final searchJson = jsonDecode(
        await searchResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(searchJson['hasMore'], isFalse);
      final searchItems = searchJson['items']! as List<Object?>;
      expect(
        FulfillmentCatalogItem.fromJson(
          searchItems.first! as Map<String, Object?>,
        ).title,
        equals('Found: dune'),
      );

      final itemResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/item',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'manga-1',
        },
      );
      expect(itemResponse.statusCode, equals(200));
      final itemJson =
          jsonDecode(await itemResponse.readAsString()) as Map<String, Object?>;
      expect(itemJson.containsKey('context'), isFalse);
      final detail = FulfillmentCatalogDetail.fromJson(
        itemJson['detail']! as Map<String, Object?>,
      );
      expect(detail.creators, equals(<String>['Author One', 'Artist One']));
      expect(detail.unitCount, equals(1));
      final chapters = itemJson['chapters']! as List<Object?>;
      expect(
        (chapters.first! as Map<String, Object?>)['chapterId'],
        equals('ch-1'),
      );

      final itemWithContextResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/item',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'manga-1',
          'context': <String, Object?>{'slug': 'sample-work', 'page': 1},
        },
      );
      expect(itemWithContextResponse.statusCode, equals(200));
      final itemWithContextJson = jsonDecode(
        await itemWithContextResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(
        itemWithContextJson['context'],
        equals(<String, Object?>{'slug': 'sample-work', 'page': 1}),
      );

      final pagesResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/pages',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'manga-1',
          'chapterId': 'ch-1',
        },
      );
      expect(pagesResponse.statusCode, equals(200));
      final pagesJson = jsonDecode(
        await pagesResponse.readAsString(),
      ) as Map<String, Object?>;
      final pages = pagesJson['pages']! as List<Object?>;
      expect(pages, hasLength(2));
      final page0 = pages[0]! as Map<String, Object?>;
      expect(page0['url'], equals('https://cdn.example.com/page-0.png'));
      expect(
        page0['headers'],
        equals(<String, Object?>{'referer': 'https://source.example.com'}),
      );
      final page1 = pages[1]! as Map<String, Object?>;
      expect(
        base64Decode(page1['base64Data']! as String),
        equals(<int>[0x89, 0x50, 0x4E, 0x47]),
      );

      final deleteResponse = await sendRequest(
        server,
        method: 'DELETE',
        path: '/rpc/v1/artifacts/${staged.stagedId}',
        contentType: null,
      );
      expect(deleteResponse.statusCode, equals(200));
      expect(fakeSession.closed, isTrue);
    });

    test('rejects disabled tachi and internal repository URLs on /rpc/v1/catalogs/fetch', () async {
      final (server, host, _, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final tachiResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/catalogs/fetch',
        body: const <String, Object?>{
          'ecosystem': 'tachi',
          'repositoryUrl': 'https://repo.example.com/index.json',
        },
      );
      expect(tachiResponse.statusCode, equals(403));

      final ssrfResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/catalogs/fetch',
        body: const <String, Object?>{
          'ecosystem': 'aidoku',
          'repositoryUrl': 'http://127.0.0.1:8080/index.min.json',
        },
      );
      expect(ssrfResponse.statusCode, equals(403));
    });

    test(
      'fetches valid raster media and rejects SVG, HTML, and loopback URLs',
      () async {
        final pngBytes = Uint8List.fromList(const <int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          0x0D,
          0x0A,
          0x1A,
          0x0A,
          0x00,
        ]);
        var requestIndex = 0;
        final responses = <http.Response>[
          http.Response.bytes(
            pngBytes,
            200,
            headers: const <String, String>{'content-type': 'text/plain'},
          ),
          http.Response.bytes(
            utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"></svg>'),
            200,
            headers: const <String, String>{'content-type': 'image/png'},
          ),
          http.Response.bytes(
            utf8.encode('<!DOCTYPE html><html><body>oops</body></html>'),
            200,
            headers: const <String, String>{'content-type': 'image/jpeg'},
          ),
        ];
        final (server, host, _, executor) = buildServer(
          directClient: MockClient((_) async => responses[requestIndex++]),
        );
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        final okResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/page.png',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(okResponse.statusCode, equals(200));
        final fetched = RunnerFetchMediaResponse.fromJson(
          jsonDecode(await okResponse.readAsString()) as Map<String, Object?>,
        );
        expect(fetched.contentType, equals('image/png'));
        expect(base64Decode(fetched.base64Bytes), equals(pngBytes));

        final svgResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/evil.svg',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(svgResponse.statusCode, equals(415));

        final htmlResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/login.html',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(htmlResponse.statusCode, equals(415));

        final loopbackResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'http://127.0.0.1:8080/secret.png',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(loopbackResponse.statusCode, equals(403));

        expect(
          RunnerMediaFetcher.defaultMaxAllowedBytes,
          equals(64 * 1024 * 1024),
        );
      },
    );

    test(
      'redacts secret-like extension settings from RPC error responses',
      () async {
        const extSecret = 'ext-auth-token-super-secret-987654';
        final (server, host, _, executor) = buildServer();
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        final aixBytes = buildSampleAixZip(id: 'secret.manga');
        final digest = sha256.convert(aixBytes).toString();
        final stageResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/artifacts/stage',
          body: StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'secret.manga',
            expectedSha256: digest,
            base64Bytes: base64Encode(aixBytes),
          ).toJson(),
        );
        expect(stageResponse.statusCode, equals(200));
        final staged = StageArtifactResponse.fromJson(
          jsonDecode(await stageResponse.readAsString())
              as Map<String, Object?>,
        );

        // Trigger resolveSession -> _toSettingsSnapshot so the secret setting
        // is registered with InkarrUnisourceHost.redactor (shared by
        // RunnerRpcServer).
        await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/sessions/browse',
          body: <String, Object?>{
            'stagedId': staged.stagedId,
            'settings': <String, Object?>{'authToken': extSecret},
          },
        );
        expect(
          host.redactor.redactString('leaked $extSecret'),
          equals('leaked ${SecretRedactor.replacement}'),
        );

        final leakingSession = _FakeUnisourceSession(
          identity: SourceIdentity(
            ecosystem: 'aidoku',
            packageId: 'secret.manga',
            sourceId: 'secret.manga',
            artifact: ArtifactBinding(
              sha256: digest,
              kind: 'aix',
              version: '1',
            ),
          ),
          browseError: const UpstreamError('Upstream echoed $extSecret'),
        );
        host.registerSession(staged.stagedId, leakingSession);

        final errorResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/sessions/browse',
          body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
        );
        expect(errorResponse.statusCode, equals(502));
        final bodyText = await errorResponse.readAsString();
        expect(bodyText, isNot(contains(extSecret)));
        expect(bodyText, contains(SecretRedactor.replacement));
      },
    );

    test('falls back through JP_PROXY_URL executor on 403/451 while rejecting internal hosts pre-DNS', () async {
      var proxyCalls = 0;
      final executor = OutboundHttpExecutor(
        jpProxyUri: Uri.parse('https://proxy.example.com:8443'),
        proxyClient: MockClient((http.Request request) async {
          proxyCalls += 1;
          expect(request.url.toString(), 'https://manga.example.com/page.png');
          return http.Response('proxied-ok', 200);
        }),
        dnsLookup: (host) async => <InternetAddress>[
          InternetAddress('93.184.216.34'),
        ],
      );
      addTearDown(executor.close);

      final directClient = _FakePublicHttpClient(
        (_) async => http.Response('geo-blocked', 403),
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        publicClient: directClient,
        httpExecutor: executor,
      );
      addTearDown(host.close);

      final ok = await host.publicClient.get(
        Uri.parse('https://manga.example.com/page.png'),
      );
      expect(ok.statusCode, 200);
      expect(ok.body, 'proxied-ok');
      expect(proxyCalls, 1);

      await expectLater(
        host.publicClient.get(Uri.parse('http://localhost/internal')),
        throwsA(isA<ForbiddenError>()),
      );
      expect(proxyCalls, 1);
    });

    test('JP_PROXY_URL 403/451 fallback matches direct redirect policy for followRedirects true/false', () async {
      final executor = OutboundHttpExecutor(
        jpProxyUri: Uri.parse('https://proxy.example.com:8443'),
        proxyClient: MockClient((http.Request request) async {
          return http.Response(
            '',
            302,
            headers: const <String, String>{
              'location': 'https://cdn.other.example.com/final.png',
            },
          );
        }),
        dnsLookup: (host) async => <InternetAddress>[
          InternetAddress('93.184.216.34'),
        ],
      );
      addTearDown(executor.close);

      final directClient = _FakePublicHttpClient(
        (_) async => http.Response('unavailable', 451),
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        publicClient: directClient,
        httpExecutor: executor,
      );
      addTearDown(host.close);

      final noRedirectRequest = http.Request(
        'GET',
        Uri.parse('https://manga.example.com/page.png'),
      )..followRedirects = false;
      final noRedirectResponse = await host.publicClient.send(
        noRedirectRequest,
      );
      expect(noRedirectResponse.statusCode, 302);
      expect(
        noRedirectResponse.headers['location'],
        'https://cdn.other.example.com/final.png',
      );
      await noRedirectResponse.stream.drain<void>();

      final followRedirectRequest = http.Request(
        'GET',
        Uri.parse('https://manga.example.com/page.png'),
      )..followRedirects = true;
      await expectLater(
        host.publicClient.send(followRedirectRequest),
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.message,
            'message',
            'Too many redirects.',
          ),
        ),
      );
    });

    test('delete artifact isolates closeSession failure and preserves 404 from stageStore', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.close-fail');
      final digest = sha256.convert(aixBytes).toString();
      final stageResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/artifacts/stage',
        body: StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.close-fail',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ).toJson(),
      );
      final staged = StageArtifactResponse.fromJson(
        jsonDecode(await stageResponse.readAsString()) as Map<String, Object?>,
      );
      final failingSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.close-fail',
          sourceId: 'demo.close-fail',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
        closeError: StateError('close boom'),
      );
      host.registerSession(staged.stagedId, failingSession);

      final objectDir = Directory(
        '${host.ephemeralCache.root.path}${Platform.pathSeparator}objects${Platform.pathSeparator}profileClose',
      );
      await objectDir.create(recursive: true);
      final objectFile = File(
        '${objectDir.path}${Platform.pathSeparator}$digest.bin',
      );
      await objectFile.writeAsBytes(aixBytes);
      await stageStore.delete(staged.stagedId);

      final deleteMissing = await sendRequest(
        server,
        method: 'DELETE',
        path: '/rpc/v1/artifacts/${staged.stagedId}',
        contentType: null,
      );
      expect(deleteMissing.statusCode, 404);
      expect(failingSession.closed, isTrue);
      expect(
        await host.trustGate.check(
          'aidoku',
          stagedArtifactTrustKey('aidoku', 'demo.close-fail'),
          digest,
        ),
        isA<TrustFailure>(),
      );
      expect(await objectFile.exists(), isFalse);
    });

    test('pruneArtifactCaches preserves shared sha256 objects and revokeStagedApproval/close handle throws', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final sharedBytes = buildSampleAixZip(id: 'demo.shared');
      final digest = sha256.convert(sharedBytes).toString();
      final reqA = StageArtifactRequest(
        ecosystem: 'aidoku',
        artifactId: 'demo.shared',
        expectedSha256: digest,
        base64Bytes: base64Encode(sharedBytes),
      );
      final stagedA = await stageStore.stage(reqA);
      host.recordStagedApproval(stagedA.stagedId, reqA, digest);
      host.recordStagedApproval('secondary-staged-id', reqA, digest);

      final objectDir = Directory(
        '${host.ephemeralCache.root.path}${Platform.pathSeparator}objects${Platform.pathSeparator}profileShared',
      );
      await objectDir.create(recursive: true);
      final objectFile = File(
        '${objectDir.path}${Platform.pathSeparator}$digest.bin',
      );
      await objectFile.writeAsBytes(sharedBytes);

      await host.pruneArtifactCaches(stagedA.stagedId);
      expect(await objectFile.exists(), isTrue);

      await host.pruneArtifactCaches('secondary-staged-id');
      expect(await objectFile.exists(), isFalse);

      // revokeStagedApproval clears and closes active session safely even on error.
      final sessionRevoke = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.shared',
          sourceId: 'demo.shared',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
        closeError: StateError('revoke close boom'),
      );
      host.registerSession(stagedA.stagedId, sessionRevoke);
      host.revokeStagedApproval(stagedA.stagedId);
      expect(sessionRevoke.closed, isTrue);

      // host.close() closes every remaining session even when one throws.
      final throwingSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.shared',
          sourceId: 'demo.shared',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
        closeError: StateError('first close boom'),
      );
      final trailingSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.shared',
          sourceId: 'demo.shared',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
      );
      host
        ..registerSession('slot-1', throwingSession)
        ..registerSession('slot-2', trailingSession);
      await host.close();
      expect(throwingSession.closed, isTrue);
      expect(trailingSession.closed, isTrue);
      expect(server.handler, isNotNull);
    });

    test('browse delegates non-empty query to session search and delete tears down state on NotFoundError', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.teardown');
      final digest = sha256.convert(aixBytes).toString();
      final stageResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/artifacts/stage',
        body: StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.teardown',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ).toJson(),
      );
      final staged = StageArtifactResponse.fromJson(
        jsonDecode(await stageResponse.readAsString()) as Map<String, Object?>,
      );
      final fakeSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.teardown',
          sourceId: 'demo.teardown',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
      );
      host.registerSession(staged.stagedId, fakeSession);

      // Browse with non-empty query delegates to search().
      final queryBrowse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'query': 'berserk',
        },
      );
      expect(queryBrowse.statusCode, 200);
      final browseJson =
          jsonDecode(await queryBrowse.readAsString()) as Map<String, Object?>;
      expect(browseJson['hasMore'], isFalse);
      final items = browseJson['items']! as List<Object?>;
      expect(
        FulfillmentCatalogItem.fromJson(items.single! as Map<String, Object?>)
            .title,
        'Found: berserk',
      );

      // Seed fake object file & remove stage store entry so delete throws 404.
      final objectDir = Directory(
        '${host.ephemeralCache.root.path}${Platform.pathSeparator}objects${Platform.pathSeparator}profileA',
      );
      await objectDir.create(recursive: true);
      final objectFile = File(
        '${objectDir.path}${Platform.pathSeparator}$digest.bin',
      );
      await objectFile.writeAsBytes(aixBytes);
      await stageStore.delete(staged.stagedId);

      final deleteMissing = await sendRequest(
        server,
        method: 'DELETE',
        path: '/rpc/v1/artifacts/${staged.stagedId}',
        contentType: null,
      );
      expect(deleteMissing.statusCode, 404);
      expect(fakeSession.closed, isTrue);
      expect(
        await host.trustGate.check(
          'aidoku',
          stagedArtifactTrustKey('aidoku', 'demo.teardown'),
          digest,
        ),
        isA<TrustFailure>(),
      );
      expect(await objectFile.exists(), isFalse);
    });

    test('concurrent resolveSession with different settings closes superseded runtime without leaking', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.slots');
      final digest = sha256.convert(aixBytes).toString();
      final stageRequest = StageArtifactRequest(
        ecosystem: 'aidoku',
        artifactId: 'demo.slots',
        expectedSha256: digest,
        base64Bytes: base64Encode(aixBytes),
      );
      final staged = await stageStore.stage(stageRequest);
      host.recordStagedApproval(staged.stagedId, stageRequest, staged.sha256);

      final firstSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.slots',
          sourceId: 'demo.slots',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
      );
      host.registerSession(
        staged.stagedId,
        firstSession,
        settings: const <String, Object?>{'lang': 'en'},
      );

      // Opening with two different settings concurrently supersedes firstSession.
      final futures = <Future<Object>>[
        host
            .resolveSession(
              staged.stagedId,
              settings: const <String, Object?>{'lang': 'ja'},
            )
            .then<Object>((s) => s, onError: (Object e) => e),
        host
            .resolveSession(
              staged.stagedId,
              settings: const <String, Object?>{'lang': 'fr'},
            )
            .then<Object>((s) => s, onError: (Object e) => e),
      ];
      await Future.wait(futures);
      expect(firstSession.closed, isTrue);
      // Wait so compiler sees server used cleanly.
      expect(server.handler, isNotNull);
    });

    test('defers session.close() on revokeStagedApproval until in-flight leased RPC completes', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.lease');
      final digest = sha256.convert(aixBytes).toString();
      final stageRequest = StageArtifactRequest(
        ecosystem: 'aidoku',
        artifactId: 'demo.lease',
        expectedSha256: digest,
        base64Bytes: base64Encode(aixBytes),
      );
      final staged = await stageStore.stage(stageRequest);
      host.recordStagedApproval(staged.stagedId, stageRequest, staged.sha256);

      final browseStarted = Completer<void>();
      final browseGate = Completer<void>();
      final leasedSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.lease',
          sourceId: 'demo.lease',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
        browseStarted: browseStarted,
        browseGate: browseGate.future,
      );
      host.registerSession(staged.stagedId, leasedSession);

      final inFlightBrowse = sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
      );
      await browseStarted.future;

      host.revokeStagedApproval(staged.stagedId);
      expect(leasedSession.closed, isFalse);

      browseGate.complete();
      final response = await inFlightBrowse;
      expect(response.statusCode, 200);
      expect(leasedSession.closed, isTrue);
    });

    test('redacts nested secret settings and sensitive auth headers in RPC error responses', () async {
      const nestedSecret = 'nested-runner-token-xyz-9988';
      const headerApiKey = 'inline-header-api-key-7766';
      const headerAuth = 'Bearer inline-bearer-token-5544';
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.nested-secret');
      final digest = sha256.convert(aixBytes).toString();
      final staged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.nested-secret',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ),
      );

      await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'settings': <String, Object?>{
            'auth': <String, Object?>{'apiToken': nestedSecret},
          },
        },
      );
      expect(
        host.redactor.redactString('leak=$nestedSecret'),
        equals('leak=${SecretRedactor.replacement}'),
      );

      final leakingSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.nested-secret',
          sourceId: 'demo.nested-secret',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
        browseError: const UpstreamError(
          'Failed with $nestedSecret; x-api-key: $headerApiKey; authorization: $headerAuth',
        ),
      );
      host.registerSession(staged.stagedId, leakingSession);

      final errorResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
      );
      expect(errorResponse.statusCode, 502);
      final bodyText = await errorResponse.readAsString();
      expect(bodyText, isNot(contains(nestedSecret)));
      expect(bodyText, isNot(contains(headerApiKey)));
      expect(bodyText, isNot(contains('inline-bearer-token-5544')));
      expect(bodyText, contains(SecretRedactor.replacement));
    });

    test('applies limit to /rpc/v1/sessions/browse and marks hasMore when truncated', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.limit');
      final digest = sha256.convert(aixBytes).toString();
      final staged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.limit',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ),
      );
      final identity = SourceIdentity(
        ecosystem: 'aidoku',
        packageId: 'demo.limit',
        sourceId: 'demo.limit',
        artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
      );
      host.registerSession(
        staged.stagedId,
        _FakeUnisourceSession(
          identity: identity,
          extraHits: <SearchHit>[
            SearchHit(
              ref: NativeMangaRef(
                source: identity,
                mangaId: 'manga-2',
                settingsRevision: 'rev-1',
              ),
              title: 'Second Work',
            ),
            SearchHit(
              ref: NativeMangaRef(
                source: identity,
                mangaId: 'manga-3',
                settingsRevision: 'rev-1',
              ),
              title: 'Third Work',
            ),
          ],
        ),
      );

      final response = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'page': 1,
          'limit': 2,
        },
      );
      expect(response.statusCode, 200);
      final payload =
          jsonDecode(await response.readAsString()) as Map<String, Object?>;
      expect(payload['items'], hasLength(2));
      expect(payload['hasMore'], isTrue);
    });

    test(
      'rejects oversized outbound request body in JP_PROXY_URL fallback client',
      () async {
        var proxyCalls = 0;
        final executor = OutboundHttpExecutor(
          jpProxyUri: Uri.parse('https://proxy.example.com:8443'),
          proxyClient: MockClient((_) async {
            proxyCalls += 1;
            return http.Response('ok', 200);
          }),
          dnsLookup: (_) async => <InternetAddress>[
            InternetAddress('93.184.216.34'),
          ],
        );
        addTearDown(executor.close);

        final host = InkarrUnisourceHost(
          cacheRootDirectory: tempDirectory,
          publicClient: _FakePublicHttpClient(
            (_) async => http.Response('blocked', 403),
          ),
          httpExecutor: executor,
        );
        addTearDown(host.close);

        final oversized = http.StreamedRequest(
          'POST',
          Uri.parse('https://manga.example.com/upload'),
        )..contentLength = maxBufferedRequestBodyBytes + 1;
        unawaited(oversized.sink.close());

        await expectLater(
          host.publicClient.send(oversized),
          throwsA(isA<ValidationError>()),
        );
        expect(proxyCalls, 0);
      },
    );

    test('preserves >24 hits without phantom hasMore when limit is omitted on browse and search', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.nolimit');
      final digest = sha256.convert(aixBytes).toString();
      final staged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.nolimit',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ),
      );
      final identity = SourceIdentity(
        ecosystem: 'aidoku',
        packageId: 'demo.nolimit',
        sourceId: 'demo.nolimit',
        artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
      );
      final extraHits = List<SearchHit>.generate(
        29,
        (index) => SearchHit(
          ref: NativeMangaRef(
            source: identity,
            mangaId: 'manga-${index + 2}',
            settingsRevision: 'rev-1',
          ),
          title: 'Work ${index + 2}',
        ),
      );
      host.registerSession(
        staged.stagedId,
        _FakeUnisourceSession(
          identity: identity,
          extraHits: extraHits,
          browseNextCursor: null,
          searchExtraHits: extraHits,
        ),
      );

      final browseResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
      );
      expect(browseResponse.statusCode, 200);
      final browsePayload = jsonDecode(
        await browseResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(browsePayload['items'], hasLength(30));
      expect(browsePayload['hasMore'], isFalse);
      expect(browsePayload.containsKey('nextCursor'), isFalse);

      final searchResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/search',
        body: <String, Object?>{'stagedId': staged.stagedId, 'query': 'all'},
      );
      expect(searchResponse.statusCode, 200);
      final searchPayload = jsonDecode(
        await searchResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(searchPayload['items'], hasLength(30));
      expect(searchPayload['hasMore'], isFalse);
      expect(searchPayload.containsKey('nextCursor'), isFalse);
    });

    test('does not redact generic secret-key values Bearer or strict in _partitionSettings', () async {
      const realSecret = 'actual-sensitive-token-value-12345';
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.generic-words');
      final digest = sha256.convert(aixBytes).toString();
      final staged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.generic-words',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ),
      );

      await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'settings': <String, Object?>{
            'auth': <String, Object?>{
              'scheme': 'Bearer',
              'mode': 'strict',
              'token': realSecret,
              'tokens': const <String>['Bearer', 'strict'],
            },
          },
        },
      );

      expect(host.redactor.redactString('Bearer strict'), 'Bearer strict');
      expect(
        host.redactor.redactString('leak=$realSecret'),
        'leak=${SecretRedactor.replacement}',
      );
    });

    test('swallows session.close errors on deferred lease release and replacement retire', () async {
      final (server, host, stageStore, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.close-swallow');
      final digest = sha256.convert(aixBytes).toString();
      final staged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.close-swallow',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ),
      );
      final identity = SourceIdentity(
        ecosystem: 'aidoku',
        packageId: 'demo.close-swallow',
        sourceId: 'demo.close-swallow',
        artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
      );

      // Deferred release close error must not clobber the HTTP 200 RPC result.
      final browseStarted = Completer<void>();
      final browseGate = Completer<void>();
      final leasedSession = _FakeUnisourceSession(
        identity: identity,
        closeError: StateError('deferred close boom'),
        browseStarted: browseStarted,
        browseGate: browseGate.future,
      );
      host.registerSession(staged.stagedId, leasedSession);

      final inFlight = sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
      );
      await browseStarted.future;
      host.revokeStagedApproval(staged.stagedId);
      browseGate.complete();
      final response = await inFlight;
      expect(response.statusCode, 200);
      expect(leasedSession.closed, isTrue);

      // Replacement retire close error must not abort calling openSession.
      final failingPrior = _FakeUnisourceSession(
        identity: identity,
        closeError: StateError('retire close boom'),
      );
      host.registerSession(
        staged.stagedId,
        failingPrior,
        settings: const <String, Object?>{'lang': 'en'},
      );
      await expectLater(
        host.resolveSession(
          staged.stagedId,
          settings: const <String, Object?>{'lang': 'ja'},
        ),
        throwsA(isA<DomainError>()),
      );
      expect(failingPrior.closed, isTrue);
    });
  });
}
