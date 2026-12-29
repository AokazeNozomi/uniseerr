import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/src/arr_server/storage/arr_records.dart';
import 'package:uniseerr_core/src/errors/domain_errors.dart';
import 'package:uniseerr_core/src/fulfillment/fulfillment_client.dart';
import 'package:uniseerr_core/src/fulfillment/fulfillment_models.dart';
import 'package:uniseerr_core/src/fulfillment/runner_rpc_models.dart';

void main() {
  group('FulfillmentModels round-trip', () {
    test('serializes and deserializes core protocol DTOs', () {
      const status = FulfillmentSystemStatus(
        appName: 'Inkarr',
        version: '0.1.0',
        mediaType: 'manga',
        capabilities: <String>['browse', 'releases'],
        providers: <FulfillmentProviderInfo>[
          FulfillmentProviderInfo(
            id: 'retail',
            name: 'Retail',
            enabled: true,
            ecosystem: 'jp',
          ),
        ],
      );
      final parsedStatus = FulfillmentSystemStatus.fromJson(status.toJson());
      expect(parsedStatus.appName, 'Inkarr');
      expect(parsedStatus.providers.single.ecosystem, 'jp');

      const detail = FulfillmentCatalogDetail(
        providerId: 'retail',
        externalId: 'RJ010000',
        canonicalUrl: 'https://example.invalid/work/RJ010000',
        title: 'Sample Work',
        creators: <String>['Circle A'],
        tags: <String>['audio'],
        contentRating: 'adult',
        description: 'Detailed summary',
        previewRefs: <String>['preview-1'],
        audioPreviewRef: 'audio-1',
        unitCount: 5,
        releaseDate: '2026-01-01',
      );
      final parsedDetail = FulfillmentCatalogDetail.fromJson(detail.toJson());
      expect(parsedDetail.description, 'Detailed summary');
      expect(parsedDetail.toSummary().externalId, 'RJ010000');

      const payload = FulfillmentRequestPayload(
        externalId: 'RJ010000',
        providerId: 'retail',
        title: 'Sample Work',
        requestedBy: 'alice',
        requestedByUserId: 7,
        uniseerrRequestId: 42,
        releaseOverride: FulfillmentReleaseOverride(guid: 'g1', indexerId: 3),
        options: <String, Object?>{'preferUsenet': true},
      );
      final parsedPayload = FulfillmentRequestPayload.fromJson(
        payload.toJson(),
      );
      expect(parsedPayload.releaseOverride?.guid, 'g1');
      expect(parsedPayload.uniseerrRequestId, 42);
      expect(parsedPayload.isAdult, isFalse);
      expect(parsedPayload.translate, isFalse);

      final enriched = FulfillmentRequestPayload.fromJson(<String, Object?>{
        'externalId': 'RJ010001',
        'providerId': 'ext-a',
        'sourceUrl':
            'https://www.dlsite.com/maniax/work/=/product_id/RJ010001.html',
        'title': 'Translated Work',
        'isAdult': true,
        'translate': true,
        'requestedBy': 'bob',
      });
      expect(enriched.isAdult, isTrue);
      expect(enriched.translate, isTrue);
      expect(enriched.toJson(), containsPair('isAdult', true));
      expect(enriched.toJson(), containsPair('translate', true));

      final fromOptions = FulfillmentRequestPayload.fromJson(<String, Object?>{
        'externalId': 'RJ010002',
        'title': 'Options Work',
        'requestedBy': 'carol',
        'options': <String, Object?>{'isAdult': true, 'translate': true},
      });
      expect(fromOptions.isAdult, isTrue);
      expect(fromOptions.translate, isTrue);

      expect(
        () => FulfillmentRequestPayload.fromJson(<String, Object?>{
          'externalId': 'RJ010003',
          'title': 'Bad Adult',
          'requestedBy': 'dave',
          'isAdult': 'yes',
        }),
        throwsFormatException,
      );
      expect(
        () => FulfillmentRequestPayload.fromJson(<String, Object?>{
          'externalId': 'RJ010004',
          'title': 'Bad Translate',
          'requestedBy': 'dave',
          'translate': 1,
        }),
        throwsFormatException,
      );
      for (final badUrl in <String>[
        'ftp://example.com/item',
        'javascript:alert(1)',
        'not-a-url',
        'https:///no-host',
      ]) {
        expect(
          () => FulfillmentRequestPayload.fromJson(<String, Object?>{
            'externalId': 'RJ010005',
            'title': 'Bad URL',
            'requestedBy': 'dave',
            'sourceUrl': badUrl,
          }),
          throwsFormatException,
        );
      }

      const libraryItem = FulfillmentLibraryItem(
        externalId: 'lib-1',
        providerId: 'retail',
        canonicalIds: <String, String>{'retail': 'RJ010000'},
        title: 'Sample Work',
        isAdult: true,
        coverRef: 'aabbcc',
        coverUrl: '/api/v1/library/lib-1/cover?providerId=retail&ref=aabbcc',
        capabilitiesState: <String, Object?>{'subtitles': 'ready'},
        updatedAt: '2026-01-02T00:00:00Z',
      );
      final parsedLibraryItem = FulfillmentLibraryItem.fromJson(
        libraryItem.toJson(),
      );
      expect(parsedLibraryItem.canonicalIds, <String, String>{
        'retail': 'RJ010000',
      });
      expect(parsedLibraryItem.coverRef, 'aabbcc');
      expect(
        parsedLibraryItem.coverUrl,
        '/api/v1/library/lib-1/cover?providerId=retail&ref=aabbcc',
      );

      const webhook = FulfillmentWebhookEvent(
        instanceId: 'inkarr-1',
        remoteRequestId: 'req-9',
        uniseerrRequestId: 42,
        status: 'completed',
        progressPercent: 100,
        stage: 'promoted',
        libraryExternalId: 'lib-1',
        isAdult: true,
      );
      expect(
        FulfillmentWebhookEvent.fromJson(webhook.toJson()).progressPercent,
        100,
      );

      const statusWithTitle = FulfillmentJobStatus(
        remoteRequestId: 'req-title-1',
        title: 'Readable Work Title',
        status: 'running',
        progressPercent: 50,
        stage: 'downloading',
      );
      final statusWithTitleJson = statusWithTitle.toJson();
      expect(statusWithTitleJson['title'], 'Readable Work Title');
      expect(
        FulfillmentJobStatus.fromJson(statusWithTitleJson).title,
        'Readable Work Title',
      );

      const statusWithoutTitle = FulfillmentJobStatus(
        remoteRequestId: 'req-title-2',
        status: 'queued',
        progressPercent: 0,
        stage: 'accepted',
      );
      final statusWithoutTitleJson = statusWithoutTitle.toJson();
      expect(statusWithoutTitleJson.containsKey('title'), isFalse);
      expect(statusWithoutTitleJson.containsKey('isAdult'), isFalse);
      expect(
        FulfillmentJobStatus.fromJson(statusWithoutTitleJson).title,
        isNull,
      );
      expect(
        FulfillmentJobStatus.fromJson(statusWithoutTitleJson).isAdult,
        isNull,
      );

      const statusAdult = FulfillmentJobStatus(
        remoteRequestId: 'req-adult-1',
        status: 'completed',
        progressPercent: 100,
        stage: 'completed',
        isAdult: true,
      );
      final statusAdultJson = statusAdult.toJson();
      expect(statusAdultJson['isAdult'], isTrue);
      expect(FulfillmentJobStatus.fromJson(statusAdultJson).isAdult, isTrue);

      const record = FulfillmentRequestRecord(
        remoteRequestId: 'req-record-1',
        providerId: 'retail',
        externalId: 'RJ010000',
        title: 'Persisted Title',
        requestedBy: 'alice',
        status: 'running',
        progressPercent: 25,
        stage: 'downloading',
        isAdult: false,
        createdAt: '2026-01-01T00:00:00Z',
        updatedAt: '2026-01-01T00:01:00Z',
      );
      final recordJobStatus = record.toJobStatus();
      expect(recordJobStatus.title, 'Persisted Title');
      expect(recordJobStatus.toJson()['title'], 'Persisted Title');
      expect(recordJobStatus.isAdult, isFalse);
      expect(recordJobStatus.toJson()['isAdult'], isFalse);

      const adultRecord = FulfillmentRequestRecord(
        remoteRequestId: 'req-record-2',
        providerId: 'retail',
        externalId: 'RJ010001',
        title: 'Adult Title',
        requestedBy: 'alice',
        status: 'completed',
        progressPercent: 100,
        stage: 'completed',
        isAdult: true,
        createdAt: '2026-01-01T00:00:00Z',
        updatedAt: '2026-01-01T00:01:00Z',
      );
      expect(adultRecord.toJobStatus().isAdult, isTrue);
      expect(adultRecord.toJobStatus().toJson()['isAdult'], isTrue);
    });
  });

  group('RunnerRpcModels round-trip', () {
    test('serializes stage artifact, fetch media, and sealed DownloadPlan', () {
      const stageReq = StageArtifactRequest(
        ecosystem: 'retail',
        artifactId: 'art-1',
        expectedSha256: 'deadbeef',
        base64Bytes: 'AQID',
      );
      expect(
        StageArtifactRequest.fromJson(stageReq.toJson()).expectedSha256,
        'deadbeef',
      );

      const fetchReq = RunnerFetchMediaRequest(
        url: 'https://example.invalid/cover.png',
        headers: <String, String>{'referer': 'https://example.invalid'},
        allowedHosts: <String>['example.invalid'],
        maxBytes: 1024,
        jpProxyPolicy: JpProxyPolicy.fallback403451,
        requireRasterImage: true,
      );
      final parsedFetch = RunnerFetchMediaRequest.fromJson(fetchReq.toJson());
      expect(parsedFetch.jpProxyPolicy, JpProxyPolicy.fallback403451);
      expect(parsedFetch.requireRasterImage, isTrue);

      const DownloadPlan archivePlan = ArchiveDownloadPlan(
        volumes: <DownloadVolume>[
          DownloadVolume(
            url: 'https://example.invalid/vol1.zip',
            filename: 'vol1.zip',
            sizeBytes: 2048,
          ),
        ],
      );
      final parsedArchive = DownloadPlan.fromJson(archivePlan.toJson());
      expect(parsedArchive, isA<ArchiveDownloadPlan>());
      expect(
        (parsedArchive as ArchiveDownloadPlan).volumes.single.sizeBytes,
        2048,
      );

      const DownloadPlan treePlan = FileTreeDownloadPlan(
        files: <DownloadTreeFile>[
          DownloadTreeFile(
            relativePath: 'track01.flac',
            url: 'https://example.invalid/track01.flac',
          ),
        ],
      );
      final parsedTree = DownloadPlan.fromJson(treePlan.toJson());
      expect(parsedTree, isA<FileTreeDownloadPlan>());
      expect(
        (parsedTree as FileTreeDownloadPlan).files.single.relativePath,
        'track01.flac',
      );
    });
  });

  group('FulfillmentClient', () {
    test(
      'sends X-Api-Key and maps the 4 fulfillment endpoints cleanly',
      () async {
        final seenRequests = <http.Request>[];
        final mockClient = MockClient((request) async {
          seenRequests.add(request);
          expect(request.headers['x-api-key'], 'secret-api-key');

          final path = request.url.path;
          if (path == '/api/v1/system/status') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'appName': 'Phonarr',
                'version': '1.0.0',
                'mediaType': 'asmr',
                'capabilities': <String>['requests'],
                'providers': <Object>[],
              }),
              200,
            );
          }
          if (path == '/api/v1/requests' && request.method == 'POST') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'remoteRequestId': 'job-1',
                'status': 'queued',
                'progressPercent': 0,
                'stage': 'accepted',
              }),
              202,
            );
          }
          if (path == '/api/v1/requests/status') {
            expect(request.url.queryParametersAll['ids'], <String>[
              'job-1',
              'job-2',
            ]);
            return http.Response(
              jsonEncode(<Object>[
                <String, Object?>{
                  'remoteRequestId': 'job-1',
                  'status': 'running',
                  'progressPercent': 45.5,
                  'stage': 'downloading',
                },
              ]),
              200,
            );
          }
          return http.Response('secret-api-key leaked', 401);
        });

        final client = FulfillmentClient(
          baseUrl: 'http://inkarr.local:8080',
          apiKey: 'secret-api-key',
          httpClient: mockClient,
        );
        addTearDown(client.close);

        final status = await client.getSystemStatus();
        expect(status.appName, 'Phonarr');

        final created = await client.createRequest(
          const FulfillmentRequestPayload(
            externalId: 'RJ1',
            title: 'Work',
            requestedBy: 'alice',
          ),
        );
        expect(created.remoteRequestId, 'job-1');

        final statuses = await client.getRequestsStatus(<String>[
          'job-1',
          'job-2',
        ]);
        expect(statuses.single.progressPercent, 45.5);

        // Verify secret redaction in HTTP error mapping.
        try {
          await client.cancelRequest('job-missing');
          fail('Expected UnauthorizedError');
        } on UnauthorizedError catch (error) {
          expect(error.message, isNot(contains('secret-api-key')));
          expect(error.message, contains('[REDACTED]'));
        }
      },
    );

    test(
      'encodes canonical IDs once in cancel path without double-encoding',
      () async {
        final seenPaths = <String>[];
        final mockClient = MockClient((request) async {
          seenPaths.add(request.url.path);
          expect(request.headers['content-type'], contains('application/json'));
          expect(request.body, '{}');
          return http.Response(
            jsonEncode(<String, Object?>{
              'remoteRequestId': 'req:42',
              'status': 'cancelled',
              'progressPercent': 0,
              'stage': 'cancelled',
            }),
            200,
          );
        });

        final client = FulfillmentClient(
          baseUrl: 'http://inkarr.local:8080/sub/',
          apiKey: 'secret-api-key',
          httpClient: mockClient,
        );
        addTearDown(client.close);

        await client.cancelRequest('req:42');
        await client.cancelRequest('item%20with spaces');

        expect(seenPaths, <String>[
          '/sub/api/v1/requests/req%3A42/cancel',
          '/sub/api/v1/requests/item%2520with%20spaces/cancel',
        ]);

        for (final invalidSegment in <String>['', '.', '..', 'bad\nid']) {
          await expectLater(
            client.cancelRequest(invalidSegment),
            throwsA(isA<ValidationError>()),
          );
        }
        for (final seenPath in seenPaths) {
          expect(seenPath, isNot(contains('%253A')));
        }
      },
    );

    test('rejects unsafe baseUrl values with userinfo or control chars', () {
      for (final badBaseUrl in <String>[
        'http://user:pass@inkarr.local:8080',
        'http://@inkarr.local:8080',
        'http://inkarr.local:8080\n',
        'http://inkarr.local\\evil',
      ]) {
        expect(
          () => FulfillmentClient(baseUrl: badBaseUrl, apiKey: 'k'),
          throwsArgumentError,
        );
      }
    });

    test(
      'wraps malformed model JSON FormatException into UpstreamError',
      () async {
        final client = FulfillmentClient(
          baseUrl: 'http://inkarr.local:8080',
          apiKey: 'secret-api-key',
          httpClient: MockClient((request) async {
            if (request.url.path == '/api/v1/requests/status') {
              return http.Response('[{"broken":true}]', 200);
            }
            return http.Response('{"broken":true}', 200);
          }),
        );
        addTearDown(client.close);

        await expectLater(
          client.getSystemStatus(),
          throwsA(isA<UpstreamError>()),
        );
        await expectLater(
          client.createRequest(
            const FulfillmentRequestPayload(
              externalId: 'RJ1',
              title: 'Work',
              requestedBy: 'alice',
            ),
          ),
          throwsA(isA<UpstreamError>()),
        );
        await expectLater(
          client.getRequestsStatus(const <String>['req-1']),
          throwsA(isA<UpstreamError>()),
        );
        await expectLater(
          client.cancelRequest('req-1'),
          throwsA(isA<UpstreamError>()),
        );
      },
    );
  });
}
