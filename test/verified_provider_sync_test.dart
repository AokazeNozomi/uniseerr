import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/services/verified_provider_sync.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

const _syntheticPortalAdapter = r'''
from provider_errors import ProviderError

PLAY_HOST = "play.example.org"
HOST = "www.example.org"

async def account(operation, data, private, permit):
    cookies = private.get("cookies", [])
    value = cookies[0]["value"] if cookies else ""
    if operation == "verifySession":
        if value == "transient-503":
            raise ProviderError("unavailable")
        if value == "transient-429":
            raise ProviderError("rate_limited")
        if value == "revoked":
            raise ProviderError("session")
        return {"verified": True}, None
    raise ProviderError("unavailable")
''';

void main() {
  const cookies = [
    ProviderCookie(
      name: 'sid',
      value: 'private-fixture',
      domain: 'example.org',
      httpOnly: true,
    ),
  ];
  ServiceInstanceRecord target(String url) => ServiceInstanceRecord(
    id: 'books',
    kind: ServiceInstanceKind.inkarr,
    name: 'Books',
    baseUrl: url,
    apiKey: 'fixture',
    enabled: true,
    isAdult: false,
    createdAt: DateTime.utc(2025),
    updatedAt: DateTime.utc(2025),
  );
  final receiver = target('https://receiver.example.org');
  late UniseerrDatabase database;
  setUp(() => database = UniseerrDatabase.inMemory());
  tearDown(() => database.close());

  test(
    'download scope requires explicit negotiation and can be removed',
    () async {
      var supports = false;
      final protocols = <String>[];
      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'sessionProtocol': 'verified-v1',
              'revision': 'a' * 32,
              if (supports) 'downloadProtocol': 'originals-v1',
            }),
            200,
          );
        }
        protocols.add(
          (jsonDecode(request.body) as Map)['sessionProtocol'] as String,
        );
        return http.Response('{}', 200);
      });
      final sync = VerifiedProviderSync(
        database,
        IntegrationService(database: database, httpClient: client),
        1,
        'example',
      );
      await sync.deliver(receiver, cookies);
      await expectLater(
        sync.deliver(receiver, cookies, originals: true),
        throwsA(isA<ServiceUnavailableError>()),
      );
      expect(sync.status(receiver)['synced'], isTrue);
      supports = true;
      await sync.deliver(receiver, cookies, originals: true);
      expect(sync.status(receiver)['downloads'], isTrue);
      await sync.deliver(receiver, cookies);
      expect(sync.status(receiver)['downloads'], isNull);
      expect(protocols, ['verified-v1', 'originals-v1', 'verified-v1']);
    },
  );

  test('no session on insecure connections or old receivers', () async {
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add(request.method);
      return http.Response('{}', 200);
    });
    final sync = VerifiedProviderSync(
      database,
      IntegrationService(database: database, httpClient: client),
      1,
      'example',
    );
    await sync.deliver(target('http://receiver.example.org'), cookies);
    await sync.deliver(receiver, cookies);
    expect(calls, ['GET']);
    expect(sync.status(receiver)['synced'], isFalse);
    expect(
      database.listSettings().toString(),
      isNot(contains('private-fixture')),
    );
  });

  test(
    'per-user sync, destination binding and durable failed disconnect',
    () async {
      var online = true;
      final calls = <String>[];
      final client = MockClient((request) async {
        calls.add(request.method);
        if (!online) return http.Response('private-fixture', 503);
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'sessionProtocol': 'verified-v1',
              'revision': 'a' * 32,
            }),
            200,
          );
        }
        if (request.method == 'PUT') {
          final body = jsonDecode(request.body) as Map;
          expect(body['revision'], 'a' * 32);
          expect(body['cookies'], [cookies.single.toJson()]);
        }
        return http.Response('{}', 200);
      });
      VerifiedProviderSync service(int user) => VerifiedProviderSync(
        database,
        IntegrationService(database: database, httpClient: client),
        user,
        'example',
      );
      await service(1).deliver(receiver, cookies);
      expect(service(1).status(receiver)['synced'], isTrue);
      expect(service(2).status(receiver)['synced'], isFalse);
      expect(
        service(1).status(target('https://other.example.org'))['synced'],
        isFalse,
      );
      online = false;
      expect(await service(1).revoke(receiver), isFalse);
      expect(service(1).pending(receiver), isTrue);
      expect(
        database.listSettings().toString(),
        isNot(contains('private-fixture')),
      );
      online = true;
      expect(await service(1).revoke(receiver), isTrue);
      expect(service(1).pending(receiver), isFalse);
      expect(calls, ['GET', 'PUT', 'DELETE', 'DELETE']);
    },
  );

  group('UserProviderService & RequestService verified-v1/originals-v1', () {
    late Directory tempDir;
    late Directory providerDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('uniseerr_verified_');
      providerDir = await Directory.systemTemp.createTemp('uniseerr_py_prov_');
      final realDir = await ProviderExtension.directory();
      for (final file in ['worker.py', 'provider_errors.py']) {
        await File.fromUri(realDir.uri.resolve(file))
            .copy(providerDir.uri.resolve(file).toFilePath());
      }
      await File.fromUri(providerDir.uri.resolve('retail.provider.json'))
          .writeAsString(
            jsonEncode({
              'apps': ['uniseerr'],
              'name': 'Synthetic Retail',
              'runtime': 'python',
              'transport': 'library',
              'cookieDomain': 'play.example.org',
              'downloadDomain': 'www.example.org',
              'downloadProtocol': 'originals-v1',
              'loginOrigin': 'https://login.example.org',
              'localSession': true,
              'sessionProtocol': 'verified-v1',
              'hosts': ['play.example.org', 'www.example.org'],
              'capabilities': ['login', 'verifySession', 'purchases'],
            }),
          );
      await File.fromUri(providerDir.uri.resolve('retail.py'))
          .writeAsString(_syntheticPortalAdapter);
      ProviderExtension.setDirectoryOverride(providerDir);
    });

    tearDown(() async {
      ProviderExtension.setDirectoryOverride(null);
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
      if (await providerDir.exists()) await providerDir.delete(recursive: true);
    });

    test('transient verification errors keep connected=true while auth rejection disconnects', () async {
      final db = UniseerrDatabase.inMemory();
      final publicClient = PublicHttpClient(
        httpsOnly: true,
        dnsLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path),
        database: db,
        providerHttpClient: publicClient,
      );
      addTearDown(() {
        app.close();
        publicClient.close();
      });

      final sessionFile = File(
        path.join(tempDir.path, 'provider_local_sessions', 'retail-1.json'),
      );
      final store = ProviderCookieStore(sessionFile);

      await store.save(const [
        ProviderCookie(
          name: 'sid',
          value: 'transient-503',
          domain: 'play.example.org',
          httpOnly: true,
        ),
      ]);
      final warn503 = await app.providerService.getSessionStatus(
        1,
        'retail',
        allowAdult: false,
      );
      expect(warn503['connected'], isTrue);
      expect(warn503['verificationWarning'], isA<String>());

      await store.save(const [
        ProviderCookie(
          name: 'sid',
          value: 'transient-429',
          domain: 'play.example.org',
          httpOnly: true,
        ),
      ]);
      final warn429 = await app.providerService.getSessionStatus(
        1,
        'retail',
        allowAdult: false,
      );
      expect(warn429['connected'], isTrue);
      expect(warn429['verificationWarning'], isA<String>());

      await store.save(const [
        ProviderCookie(
          name: 'sid',
          value: 'revoked',
          domain: 'play.example.org',
          httpOnly: true,
        ),
      ]);
      final rejected = await app.providerService.getSessionStatus(
        1,
        'retail',
        allowAdult: false,
      );
      expect(rejected['connected'], isFalse);
    });

    test('bulk sync preserves download grants, explicit toggle downgrades, and approveRequest enforces grant', () async {
      final db = UniseerrDatabase.inMemory();
      final sentProtocols = <String, List<String>>{};
      final downloadFlags = <String, bool>{'ink-a': false, 'ink-b': false};
      final internalClient = MockClient((request) async {
        final id = request.url.host;
        if (request.url.path.endsWith('/session')) {
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode({
                'sessionProtocol': 'verified-v1',
                'downloadProtocol': 'originals-v1',
                'downloads': downloadFlags[id] ?? false,
                'revision': 'a' * 32,
              }),
              200,
            );
          }
          if (request.method == 'PUT') {
            final body = jsonDecode(request.body) as Map;
            final proto = body['sessionProtocol'] as String;
            sentProtocols.putIfAbsent(id, () => []).add(proto);
            downloadFlags[id] = proto == 'originals-v1';
            return http.Response('{}', 200);
          }
        }
        return http.Response('{}', 200);
      });
      final publicClient = PublicHttpClient(
        httpsOnly: true,
        dnsLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      final app = UniseerrApp.create(
        config: UniseerrConfig(configDir: tempDir.path),
        database: db,
        internalHttpClient: internalClient,
        providerHttpClient: publicClient,
      );
      addTearDown(() {
        app.close();
        publicClient.close();
      });

      final admin = db.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: false,
      );
      final sessionToken = 'interactive-session-token';
      db.createSession(
        tokenHash: sha256Hex(sessionToken),
        userId: admin.id,
        expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
      final member = db.createUser(
        username: 'member',
        displayName: 'Member',
        role: UserRole.user,
        allowAdult: false,
      );
      db
        ..createInstance(
          id: 'ink-a',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr A',
          baseUrl: 'https://ink-a',
          apiKey: 'key-a',
          mediaTypes: const [MediaType.manga],
        )
        ..createInstance(
          id: 'ink-b',
          kind: ServiceInstanceKind.inkarr,
          name: 'Inkarr B',
          baseUrl: 'https://ink-b',
          apiKey: 'key-b',
          mediaTypes: const [MediaType.manga],
        );

      final sessionFile = File(
        path.join(
          tempDir.path,
          'provider_local_sessions',
          'retail-${admin.id}.json',
        ),
      );
      await ProviderCookieStore(sessionFile).save(const [
        ProviderCookie(
          name: 'sid',
          value: 'ok',
          domain: 'play.example.org',
          httpOnly: true,
        ),
        ProviderCookie(
          name: 'store',
          value: 'ok',
          domain: 'www.example.org',
          httpOnly: true,
        ),
      ]);

      Future<shelf.Response> putSession(
        Map<String, Object?> body,
      ) async => app.handler(
        shelf.Request(
          'PUT',
          Uri.parse(
            'http://localhost:8080/api/v1/users/me/providers/retail/session',
          ),
          headers: {
            'cookie': 'uniseerr_session=$sessionToken',
            'origin': 'http://localhost:8080',
            'content-type': 'application/json',
          },
          body: jsonEncode(body),
        ),
      );

      // Raw cookie import is rejected for localSession provider.
      expect((await putSession({'cookie': 'sid=raw'})).statusCode, 503);
      // Invalid download toggle payload is rejected.
      expect(
        (await putSession({'downloadInstanceId': 'ink-a', 'downloads': 'yes'}))
            .statusCode,
        400,
      );
      // Authorize downloads on ink-a only.
      expect(
        (await putSession({'downloadInstanceId': 'ink-a'})).statusCode,
        200,
      );
      // Bulk sync preserves originals-v1 on ink-a and keeps ink-b read-only.
      final bulk = await putSession({'sync': true});
      expect(bulk.statusCode, 200);
      final bulkJson =
          jsonDecode(await bulk.readAsString()) as Map<String, Object?>;
      final synced = (bulkJson['syncedInstances'] as List)
          .cast<Map<String, Object?>>();
      expect(
        synced.firstWhere((e) => e['instanceId'] == 'ink-a')['downloads'],
        isTrue,
      );
      expect(
        synced.firstWhere((e) => e['instanceId'] == 'ink-b')['downloads'],
        isNull,
      );
      expect(sentProtocols['ink-a'], ['originals-v1', 'originals-v1']);
      expect(sentProtocols['ink-b'], ['verified-v1']);

      // Explicitly downgrade ink-a back to read-only.
      final downgrade = await putSession({
        'downloadInstanceId': 'ink-a',
        'downloads': false,
      });
      expect(downgrade.statusCode, 200);
      expect(downloadFlags['ink-a'], isFalse);

      // approveRequest rejects approving onto ink-b (no download grant)
      // before transitioning status from pending.
      final pendingReq = db.createMediaRequest(
        mediaId: const CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'retail',
          externalId: 'RJ123456',
        ),
        title: 'Pending Work',
        isAdult: false,
        requestedByUserId: member.id,
        status: RequestStatus.pending,
        fulfillmentInstanceId: 'ink-a',
        stage: 'pending_approval',
      );
      await expectLater(
        app.requestService.approveRequest(
          admin: admin,
          serverAllowAdult: false,
          requestId: pendingReq.id,
          targetInstanceId: 'ink-b',
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(
        db.getMediaRequestById(pendingReq.id)!.status,
        RequestStatus.pending,
      );
    });
  });
}
