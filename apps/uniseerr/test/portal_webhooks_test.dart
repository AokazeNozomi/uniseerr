import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'test_support.dart';

Future<void> main() async {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_webhooks_test_');
  });

  test(
    'OpenAPI 3.1 route coverage matches every registered route in UniseerrApp',
    () {
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path),
        database: UniseerrDatabase.inMemory(),
      );
      addTearDown(app.close);

      final specYaml = File('docs/api/openapi.yaml').readAsStringSync();
      final report = verifyOpenApiRouteCoverage(
        openApiYamlOrJson: specYaml,
        registeredRoutes: app.routeRegistry.routes,
      );
      expect(report.missingInSpec, isEmpty);
      expect(report.extraInSpec, isEmpty);
      expect(report.untaggedOperations, isEmpty);
      expect(report.isValid, isTrue);
    },
  );

  test('Instance-bound HMAC webhook blocks cross-instance spoofing (403), expired timestamp (401), and invalid signature (401)', () async {
    final now = DateTime.utc(2026, 12, 23, 21, 0);
    final database = UniseerrDatabase.inMemory();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      clock: () => now,
    );
    addTearDown(app.close);

    database
      ..instances.createInstance(
        id: 'inkarr-a',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr A',
        baseUrl: 'http://inkarr-a:8080',
        apiKey: 'key-a',
        webhookSecret: 'secret-a',
      )
      ..instances.createInstance(
        id: 'inkarr-b',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr B',
        baseUrl: 'http://inkarr-b:8080',
        apiKey: 'key-b',
        webhookSecret: 'secret-b',
      );

    final requestRow = database.requests.createMediaRequest(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ111111',
      ),
      title: 'Test Manga',
      isAdult: false,
      status: RequestStatus.submitted,
      fulfillmentInstanceId: 'inkarr-a',
      remoteRequestId: 'remote-1',
    );

    final freshTimestamp = '${now.millisecondsSinceEpoch ~/ 1000}';
    final staleTimestamp = '${(now.millisecondsSinceEpoch ~/ 1000) - 360}';

    // 1. Valid HMAC from Instance B trying to update Instance A's request -> 403!
    final spoofBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-b',
        'remoteRequestId': 'remote-1',
        'uniseerrRequestId': requestRow.id,
        'status': 'available',
        'progressPercent': 100.0,
        'stage': 'completed',
        'isAdult': false,
      }),
    );
    final spoofSig = HmacWebhookSigner.sign(
      secret: 'secret-b',
      timestamp: freshTimestamp,
      body: spoofBody,
    );
    final spoofResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-b'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': spoofSig,
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: spoofBody,
      ),
    );
    expect(spoofResponse.statusCode, 403);

    // 2. Expired timestamp (>300s) -> 401!
    final validBody = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-a',
        'remoteRequestId': 'remote-1',
        'uniseerrRequestId': requestRow.id,
        'status': 'downloading',
        'progressPercent': 50.0,
        'stage': 'downloading',
        'isAdult': false,
      }),
    );
    final staleSig = HmacWebhookSigner.sign(
      secret: 'secret-a',
      timestamp: staleTimestamp,
      body: validBody,
    );
    final staleResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': staleSig,
          'x-uniseerr-timestamp': staleTimestamp,
        },
        body: validBody,
      ),
    );
    expect(staleResponse.statusCode, 401);

    // 3. Invalid signature -> 401!
    final badSigResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': 'sha256=deadbeef',
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(badSigResponse.statusCode, 401);

    // 4. Valid HMAC from owning Instance A -> 200 and updates progress!
    final validSig = HmacWebhookSigner.sign(
      secret: 'secret-a',
      timestamp: freshTimestamp,
      body: validBody,
    );
    final mixed = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-webhook-signature': validSig,
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(mixed.statusCode, 401);
    final okResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': validSig,
          'x-uniseerr-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(okResponse.statusCode, 200);
    final updated = database.requests.getMediaRequestById(requestRow.id)!;
    expect(updated.status, RequestStatus.downloading);
    expect(updated.progressPercent, 50.0);
    database.requests.updateMediaRequest(
      requestRow.id,
      status: RequestStatus.available,
      progressPercent: 100,
    );
    final replay = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: {
          'content-type': 'application/json',
          'x-webhook-signature': validSig,
          'x-webhook-timestamp': freshTimestamp,
        },
        body: validBody,
      ),
    );
    expect(replay.statusCode, 200);
    expect((jsonDecode(await replay.readAsString()) as Map)['ignored'], isTrue);
    expect(
      database.requests.getMediaRequestById(requestRow.id)!.status,
      RequestStatus.available,
    );
  });

  test('Signed webhook with blank stage, remoteRequestId, and error succeeds without 400 or blank notification', () async {
    final now = DateTime.utc(2026, 12, 23, 21, 0);
    final notifications = <Map<String, Object?>>[];
    final database = UniseerrDatabase.inMemory()
      ..settings.set('sfwWebhookUrl', 'https://hooks.example.com/sfw')
      ..instances.createInstance(
        id: 'inkarr-a',
        kind: ServiceInstanceKind.inkarr,
        name: 'Inkarr A',
        baseUrl: 'http://inkarr-a:8080',
        apiKey: 'key-a',
        webhookSecret: 'secret-a',
      );
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      notificationHttpClient: MockClient((request) async {
        notifications.add(jsonDecode(request.body) as Map<String, Object?>);
        return http.Response('ok', 200);
      }),
      clock: () => now,
    );
    addTearDown(app.close);

    final requestRow = database.requests.createMediaRequest(
      mediaId: CanonicalMediaId(
        mediaType: MediaType.manga,
        providerId: testStore.key,
        externalId: 'RJ222222',
      ),
      title: 'Blank Field Manga',
      isAdult: false,
      status: RequestStatus.submitted,
      stage: 'downloading',
      fulfillmentInstanceId: 'inkarr-a',
      remoteRequestId: 'remote-blank-test',
    );
    final ts = '${now.millisecondsSinceEpoch ~/ 1000}';
    final body = utf8.encode(
      jsonEncode(<String, Object?>{
        'instanceId': 'inkarr-a',
        'remoteRequestId': '   ',
        'uniseerrRequestId': requestRow.id,
        'status': 'failed',
        'progressPercent': 40.0,
        'stage': '   ',
        'error': '   ',
        'isAdult': false,
      }),
    );
    final resp = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8080/api/v1/webhooks/fulfillment/inkarr-a'),
        headers: <String, String>{
          'content-type': 'application/json',
          'x-uniseerr-signature': HmacWebhookSigner.sign(
            secret: 'secret-a',
            timestamp: ts,
            body: body,
          ),
          'x-uniseerr-timestamp': ts,
        },
        body: body,
      ),
    );
    expect(resp.statusCode, 200);
    final updated = database.requests.getMediaRequestById(requestRow.id)!;
    expect(updated.status, RequestStatus.failed);
    expect(updated.remoteRequestId, 'remote-blank-test');
    expect(updated.stage, 'downloading');
    expect(updated.error, isNull);
    expect(notifications, hasLength(1));
    expect(notifications.single['message'], 'Fulfillment failed in Inkarr A.');
  });
}
