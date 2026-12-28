import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import 'test_support.dart';

String _sampleExtensionScript({
  required String id,
  required String name,
  String version = '1.0.0',
  List<String> hosts = const <String>['api.ext.example.com'],
  List<String> covers = const <String>['cdn.ext.example.com'],
  List<String> media = const <String>['movie'],
  String contentRating = 'mixed',
  List<Map<String, Object?>>? rails,
  List<Map<String, Object?>> settings = const <Map<String, Object?>>[],
}) {
  final manifest = <String, Object?>{
    'id': id,
    'name': name,
    'version': version,
    'description': 'Fixture extension for $id.',
    'apps': const <String>['uniseerr'],
    'hosts': hosts,
    'covers': covers,
    'media': media,
    'contentRating': contentRating,
    'languages': const <String>['en'],
    'rails':
        rails ??
        <Map<String, Object?>>[
          <String, Object?>{
            'id': 'featured',
            'label': '$name Featured',
            'mediaType': media.first,
          },
        ],
    'settings': settings,
  };
  final hostLiteral = jsonEncode(hosts.first);
  return '''
function* provider(operation, input) {
  if (operation === 'manifest') {
    return ${jsonEncode(manifest)};
  }
  const response = yield {
    host: $hostLiteral,
    method: 'GET',
    path: '/' + operation,
    query: {
      rail: input.rail ? String(input.rail) : '',
      query: input.query ? String(input.query) : '',
      id: input.id ? String(input.id) : '',
      allowAdult: String(Boolean(input.allowAdult)),
    },
  };
  const payload = JSON.parse(response.body);
  return payload;
}
''';
}

Map<String, Object?> _repoEntryJson({
  required String id,
  required String name,
  required String scriptUrl,
  String version = '1.0.0',
  String sha256 = '',
  List<String> hosts = const <String>['api.ext.example.com'],
  List<String> covers = const <String>['cdn.ext.example.com'],
  List<String> media = const <String>['movie'],
  String contentRating = 'mixed',
  List<Map<String, Object?>>? rails,
  List<Map<String, Object?>> settings = const <Map<String, Object?>>[],
}) => <String, Object?>{
  'id': id,
  'name': name,
  'version': version,
  'description': 'Entry $id',
  'apps': const <String>['uniseerr'],
  'hosts': hosts,
  'covers': covers,
  'media': media,
  'contentRating': contentRating,
  'languages': const <String>['en'],
  'rails':
      rails ??
      <Map<String, Object?>>[
        <String, Object?>{
          'id': 'featured',
          'label': '$name Featured',
          'mediaType': media.first,
        },
      ],
  'settings': settings,
  'scriptUrl': scriptUrl,
  if (sha256.isNotEmpty) 'sha256': sha256,
};

String _sha256(String content) =>
    sha256.convert(utf8.encode(content)).toString().toLowerCase();

Future<shelf.Response> _send(
  UniseerrApp app,
  String method,
  String targetPath, {
  String? apiKey,
  Object? body,
}) async {
  final upperMethod = method.toUpperCase();
  final needsJsonHeader =
      body != null ||
      upperMethod == 'POST' ||
      upperMethod == 'PUT' ||
      upperMethod == 'PATCH';
  return await app.handler(
    shelf.Request(
      method,
      Uri.parse('http://localhost:8080$targetPath'),
      headers: <String, String>{
        'x-api-key': ?apiKey,
        if (needsJsonHeader) 'content-type': 'application/json',
      },
      body: body == null ? null : jsonEncode(body),
    ),
  );
}

({UniseerrApp app, String adminKey, String userKey, UserRecord user})
_createApp({
  required Directory configDir,
  UniseerrDatabase? database,
  String? tmdbApiKey,
  bool allowAdultContent = true,
  bool userAllowAdult = false,
  http.Client? extensionRepoHttpClient,
  http.Client? metadataHttpClient,
  http.Client? publicCoverHttpClient,
  ProviderPool? providerPool,
  Duration? discoverExtensionTimeout,
  DateTime? now,
}) {
  final fixedNow = now ?? DateTime.utc(2026, 12, 28, 12, 0);
  final resolvedDb = database ?? UniseerrDatabase.inMemory()
    ..setSetting('allowAdultContent', allowAdultContent.toString());
  final app = UniseerrApp.create(
    config: UniseerrConfig(
      configDir: configDir.path,
      allowAdultContent: allowAdultContent,
      tmdbApiKey: tmdbApiKey,
    ),
    database: resolvedDb,
    extensionRepoHttpClient: extensionRepoHttpClient,
    metadataHttpClient: metadataHttpClient,
    publicCoverHttpClient: publicCoverHttpClient,
    providerPool: providerPool,
    discoverExtensionTimeout: discoverExtensionTimeout,
    clock: () => fixedNow,
  );
  addTearDown(app.close);

  final admin =
      resolvedDb.getUserByUsername('admin') ??
      resolvedDb.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
        now: fixedNow,
      );
  final member =
      resolvedDb.getUserByUsername('member') ??
      resolvedDb.createUser(
        username: 'member',
        displayName: 'Member',
        role: UserRole.user,
        allowAdult: userAllowAdult,
        now: fixedNow,
      );
  final adminKey =
      app.authService.createPersonalApiKey(user: admin, name: 'admin')['key']!
          as String;
  final userKey =
      app.authService.createPersonalApiKey(user: member, name: 'member')['key']!
          as String;
  return (app: app, adminKey: adminKey, userKey: userKey, user: member);
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_metadata_ext_test_');
  });

  group('Migration v3 -> v4 and built-in tombstones', () {
    test('upgrades v3 database preserving existing data and persists built-in tombstones across reopen', () async {
      final dbPath = path.join(tempDir.path, 'UniSeerr.db');
      final initial = UniseerrDatabase.open(dbPath);
      final admin = initial.createInitialAdmin(
        username: 'admin',
        displayName: 'Admin',
        allowAdult: true,
      );
      initial.upsertLibraryItem(
        id: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '101',
        ),
        title: 'Preserved Movie',
        isAdult: false,
      );
      initial.createWatchRule(
        userId: admin.id,
        name: 'Preserved Rule',
        mediaType: MediaType.movie,
        providerId: 'tmdb',
        query: 'preserved',
      );
      initial.close();

      // Rewind schema_migrations to v3 and drop v4 tables to simulate upgrade.
      final raw = sqlite3.open(dbPath);
      try {
        raw
          ..execute('DROP TABLE IF EXISTS metadata_builtin_tombstones;')
          ..execute('DROP TABLE IF EXISTS metadata_extensions;')
          ..execute('DROP TABLE IF EXISTS metadata_repo_entries;')
          ..execute('DROP TABLE IF EXISTS metadata_extension_repos;')
          ..execute('DELETE FROM schema_migrations WHERE version >= 4;');
      } finally {
        raw.dispose();
      }

      final upgradedDb = UniseerrDatabase.open(dbPath);
      expect(upgradedDb.manager.schemaVersion, 4);
      expect(
        upgradedDb.listLibraryItems(allowAdult: true).map((item) => item.title),
        <String>['Preserved Movie'],
      );
      expect(upgradedDb.listWatchRules().map((rule) => rule.name), <String>[
        'Preserved Rule',
      ]);

      final first = _createApp(
        configDir: tempDir,
        database: upgradedDb,
        tmdbApiKey: 'env-tmdb-secret-9999',
      );

      // Built-ins are seeded automatically with env fallback never leaked.
      final listResp = await _send(
        first.app,
        'GET',
        '/api/v1/extensions',
        apiKey: first.adminKey,
      );
      expect(listResp.statusCode, 200);
      final listBodyText = await listResp.readAsString();
      expect(listBodyText, isNot(contains('env-tmdb-secret-9999')));
      final listJson = jsonDecode(listBodyText) as Map<String, Object?>;
      final items = (listJson['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(items.map((item) => item['id']).toSet(), <String>{
        'tmdb',
        'anilist',
      });
      final tmdbItem = items.firstWhere((item) => item['id'] == 'tmdb');
      final tmdbFields = (tmdbItem['settings']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final apiKeyField = tmdbFields.firstWhere((f) => f['key'] == 'apiKey');
      expect(apiKeyField['hasValue'], isTrue);
      expect(apiKeyField['usesEnvFallback'], isTrue);
      expect(apiKeyField.containsKey('value'), isFalse);

      // Remove built-in TMDB (records tombstone).
      final deleteResp = await _send(
        first.app,
        'DELETE',
        '/api/v1/extensions/tmdb',
        apiKey: first.adminKey,
      );
      expect(deleteResp.statusCode, 204);
      first.app.close();
      upgradedDb.close();

      // Reopen database and app; TMDB must stay absent because of tombstone.
      final reopenedDb = UniseerrDatabase.open(dbPath);
      addTearDown(reopenedDb.close);
      final second = _createApp(configDir: tempDir, database: reopenedDb);
      final afterReopen = jsonDecode(
        await (await _send(
          second.app,
          'GET',
          '/api/v1/extensions',
          apiKey: second.adminKey,
        )).readAsString(),
      ) as Map<String, Object?>;
      final idsAfterReopen = (afterReopen['items']! as List<Object?>)
          .cast<Map<String, Object?>>()
          .map((item) => item['id'])
          .toList();
      expect(idsAfterReopen, <String>['anilist']);

      // Restore built-ins clears tombstone and re-seeds TMDB.
      final restoreResp = await _send(
        second.app,
        'POST',
        '/api/v1/extensions/restore-builtins',
        apiKey: second.adminKey,
      );
      expect(restoreResp.statusCode, 200);
      final restoreJson =
          jsonDecode(await restoreResp.readAsString()) as Map<String, Object?>;
      expect(restoreJson['restored'], <String>['tmdb']);
    });
  });

  group('Repository sync, SSRF guard, and RBAC', () {
    test(
      'enforces 5000-entry cap, single-txn rollback, and SSRF rejection',
      () async {
        var repoMode = 'valid';
        final repoClient = MockClient((request) async {
          if (repoMode == 'valid') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'extensions': <Map<String, Object?>>[
                  _repoEntryJson(
                    id: 'alpha',
                    name: 'Alpha',
                    scriptUrl: 'https://repo.example.com/alpha.js',
                  ),
                ],
              }),
              200,
            );
          }
          if (repoMode == 'over_cap') {
            final entries = List<Map<String, Object?>>.generate(
              5001,
              (index) => _repoEntryJson(
                id: 'ext_$index',
                name: 'Ext $index',
                scriptUrl: 'https://repo.example.com/ext_$index.js',
              ),
            );
            return http.Response(
              jsonEncode(<String, Object?>{'extensions': entries}),
              200,
            );
          }
          if (repoMode == 'ssrf_entry') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'extensions': <Map<String, Object?>>[
                  _repoEntryJson(
                    id: 'bad',
                    name: 'Bad',
                    scriptUrl: 'https://192.168.1.10/bad.js',
                  ),
                ],
              }),
              200,
            );
          }
          return http.Response('unexpected', 500);
        });

        final fixture = _createApp(
          configDir: tempDir,
          extensionRepoHttpClient: repoClient,
        );

        // Non-admin rejected across all /api/v1/extensions/* routes.
        for (final (method, targetPath, body) in <(String, String, Object?)>[
          ('GET', '/api/v1/extensions', null),
          ('GET', '/api/v1/extensions/repos', null),
          (
            'POST',
            '/api/v1/extensions/repos',
            const <String, Object?>{
              'name': 'R',
              'url': 'https://repo.example.com/index.json',
            },
          ),
          ('POST', '/api/v1/extensions/repos/abc/sync', null),
          ('DELETE', '/api/v1/extensions/repos/abc', null),
          (
            'POST',
            '/api/v1/extensions/install',
            const <String, Object?>{'extensionId': 'alpha'},
          ),
          (
            'POST',
            '/api/v1/extensions/tmdb/approve',
            <String, Object?>{'expectedSha256': 'a' * 64},
          ),
          (
            'PATCH',
            '/api/v1/extensions/tmdb',
            const <String, Object?>{'enabled': false},
          ),
          ('GET', '/api/v1/extensions/tmdb/settings', null),
          (
            'PUT',
            '/api/v1/extensions/tmdb/settings',
            const <String, Object?>{'apiKey': 'x'},
          ),
          ('DELETE', '/api/v1/extensions/tmdb', null),
          ('POST', '/api/v1/extensions/restore-builtins', null),
        ]) {
          final resp = await _send(
            fixture.app,
            method,
            targetPath,
            apiKey: fixture.userKey,
            body: body,
          );
          expect(
            resp.statusCode,
            403,
            reason: 'Expected 403 for non-admin $method $targetPath',
          );
        }

        // Reject private, loopback, and non-HTTPS repository URLs.
        for (final badUrl in const <String>[
          'http://repo.example.com/index.json',
          'https://127.0.0.1/index.json',
          'https://10.0.0.5/index.json',
          'https://192.168.1.50/index.json',
          'https://localhost/index.json',
        ]) {
          final resp = await _send(
            fixture.app,
            'POST',
            '/api/v1/extensions/repos',
            apiKey: fixture.adminKey,
            body: <String, Object?>{'name': 'Bad Repo', 'url': badUrl},
          );
          expect(resp.statusCode, 400, reason: 'Expected 400 for $badUrl');
        }

        // Add and sync valid repo.
        final addRepo = await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/repos',
          apiKey: fixture.adminKey,
          body: const <String, Object?>{
            'name': 'Community Repo',
            'url': 'https://repo.example.com/index.json',
          },
        );
        expect(addRepo.statusCode, 201);
        final repoId =
            (jsonDecode(await addRepo.readAsString())
                    as Map<String, Object?>)['id']!
                as String;

        final syncOk = await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/repos/$repoId/sync',
          apiKey: fixture.adminKey,
        );
        expect(syncOk.statusCode, 200);
        expect(
          (jsonDecode(await syncOk.readAsString())
              as Map<String, Object?>)['synced'],
          1,
        );

        // Over 5,000 entries fails without wiping previous synced row.
        repoMode = 'over_cap';
        final syncOverCap = await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/repos/$repoId/sync',
          apiKey: fixture.adminKey,
        );
        expect(syncOverCap.statusCode, 400);
        expect(
          fixture.app.database.metadataExtensions.listRepoEntries(
            repoId: repoId,
          ),
          hasLength(1),
        );

        // Private scriptUrl entry fails without wiping previous synced row.
        repoMode = 'ssrf_entry';
        final syncSsrf = await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/repos/$repoId/sync',
          apiKey: fixture.adminKey,
        );
        expect(syncSsrf.statusCode, 400);
        expect(
          fixture.app.database.metadataExtensions
              .listRepoEntries(repoId: repoId)
              .single
              .extensionId,
          'alpha',
        );
      },
    );
  });

  group('Install, Trust Gate, secret settings, eviction, and dynamic CoverStore', () {
    test('gates install behind constant-time SHA-256 Trust Gate, redacts secrets, evicts pool, and updates CoverStore hosts dynamically', () async {
      final extScript = _sampleExtensionScript(
        id: 'cinehub',
        name: 'CineHub',
        hosts: const <String>['api.cinehub.example.com'],
        covers: const <String>['cdn.cinehub.example.com'],
        settings: const <Map<String, Object?>>[
          <String, Object?>{
            'key': 'apiToken',
            'label': 'API Token',
            'type': 'secret',
            'secret': true,
            'required': true,
            'inject': <String, Object?>{
              'kind': 'header',
              'name': 'Authorization',
              'hosts': <String>['api.cinehub.example.com'],
            },
          },
          <String, Object?>{
            'key': 'region',
            'label': 'Region',
            'type': 'select',
            'options': <String>['US', 'JP'],
            'defaultValue': 'US',
          },
        ],
      );
      final extSha = _sha256(extScript);

      final repoClient = MockClient((request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                _repoEntryJson(
                  id: 'cinehub',
                  name: 'CineHub',
                  scriptUrl: 'https://repo.example.com/cinehub.js',
                  sha256: extSha,
                  hosts: const <String>['api.cinehub.example.com'],
                  covers: const <String>['cdn.cinehub.example.com'],
                ),
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/cinehub.js') {
          return http.Response(extScript, 200);
        }
        return http.Response('not found', 404);
      });

      final coverClient = MockClient((request) async {
        return http.Response.bytes(
          validPngBytes,
          200,
          headers: const <String, String>{'content-type': 'image/png'},
        );
      });

      final metadataClient = MockClient((request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'mediaType': 'movie',
                'externalId': '42',
                'title': 'CineHub Item',
                'isAdult': false,
              },
            ],
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final pool = ProviderPool(workers: 1);
      addTearDown(pool.close);
      final fixture = _createApp(
        configDir: tempDir,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: metadataClient,
        publicCoverHttpClient: coverClient,
        providerPool: pool,
      );

      final repoResp = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{
          'name': 'CineHub Repo',
          'url': 'https://repo.example.com/index.json',
        },
      );
      final repoId =
          (jsonDecode(await repoResp.readAsString())
                  as Map<String, Object?>)['id']!
              as String;
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos/$repoId/sync',
        apiKey: fixture.adminKey,
      );

      // Install starts unapproved and disabled.
      final installResp = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/install',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'repoId': repoId, 'extensionId': 'cinehub'},
      );
      expect(installResp.statusCode, 201);
      final installed =
          jsonDecode(await installResp.readAsString()) as Map<String, Object?>;
      expect(installed['status'], 'pending_approval');
      expect(installed['enabled'], isFalse);
      expect(installed['isApproved'], isFalse);
      expect(installed['expectedSha256'], extSha);

      // Cover host from unapproved extension MUST be rejected.
      final coverUrl = fixture.app.coverStore.registerCover(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'cinehub',
          externalId: '42',
        ),
        isAdult: false,
        remoteUrl: 'https://cdn.cinehub.example.com/poster.png',
      );
      final coverToken = CoverStore.extractTokenFromUrl(coverUrl)!;
      await expectLater(
        () => fixture.app.coverStore.fetchByToken(
          token: coverToken,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      // Enabling before Trust Gate approval fails with 403.
      final enableBeforeApprove = await _send(
        fixture.app,
        'PATCH',
        '/api/v1/extensions/cinehub',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'enabled': true},
      );
      expect(enableBeforeApprove.statusCode, 403);

      // Mismatched SHA-256 fails with 409.
      final badApprove = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/cinehub/approve',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'expectedSha256': '0' * 64},
      );
      expect(badApprove.statusCode, 409);

      // Correct SHA-256 approves and enables.
      final okApprove = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/cinehub/approve',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'expectedSha256': extSha},
      );
      expect(okApprove.statusCode, 200);
      final approved =
          jsonDecode(await okApprove.readAsString()) as Map<String, Object?>;
      expect(approved['status'], 'approved');
      expect(approved['isApproved'], isTrue);
      expect(approved['enabled'], isTrue);

      // Dynamic CoverStore now allows approved extension host.
      final servedCover = await fixture.app.coverStore.fetchByToken(
        token: coverToken,
        serverAllowAdult: true,
        userAllowAdult: true,
      );
      expect(servedCover.contentType, 'image/png');

      // Delete repo keeps installed extension intact with cleared sourceRepoId.
      final deleteRepo = await _send(
        fixture.app,
        'DELETE',
        '/api/v1/extensions/repos/$repoId',
        apiKey: fixture.adminKey,
      );
      expect(deleteRepo.statusCode, 204);
      expect(
        fixture.app.database.metadataExtensions
            .getInstalledById('cinehub')!
            .sourceRepoId,
        isNull,
      );

      // Secret settings validation + redaction + SecretRedactor registration.
      const rawSecret = 'super-secret-cinehub-token-12345';
      final badKeyResp = await _send(
        fixture.app,
        'PUT',
        '/api/v1/extensions/cinehub/settings',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'unknownKey': 'abc'},
      );
      expect(badKeyResp.statusCode, 400);

      final badSelectResp = await _send(
        fixture.app,
        'PUT',
        '/api/v1/extensions/cinehub/settings',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'region': 'XX'},
      );
      expect(badSelectResp.statusCode, 400);

      final badControlResp = await _send(
        fixture.app,
        'PUT',
        '/api/v1/extensions/cinehub/settings',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'apiToken': 'bad\r\nheader'},
      );
      expect(badControlResp.statusCode, 400);

      final putSettingsResp = await _send(
        fixture.app,
        'PUT',
        '/api/v1/extensions/cinehub/settings',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'apiToken': rawSecret, 'region': 'JP'},
      );
      expect(putSettingsResp.statusCode, 200);
      final putSettingsBody = await putSettingsResp.readAsString();
      expect(putSettingsBody, isNot(contains(rawSecret)));
      expect(
        fixture.app.redactor.redactString('leak $rawSecret'),
        'leak [REDACTED]',
      );

      // Sending placeholder preserves existing secret.
      await _send(
        fixture.app,
        'PUT',
        '/api/v1/extensions/cinehub/settings',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'apiToken': '[REDACTED]'},
      );
      expect(
        fixture.app.database.metadataExtensions
            .getInstalledById('cinehub')!
            .settings['apiToken'],
        rawSecret,
      );

      // Warm QuickJS engine, then verify eviction on settings update.
      final host = await fixture.app.metadataExtensionService.getHost(
        'cinehub',
      );
      try {
        await host.invoke('browse', const <String, Object?>{
          'rail': 'featured',
        });
      } finally {
        host.close();
      }
      expect(await pool.debugEngineIdsFor('cinehub'), contains('cinehub'));

      await _send(
        fixture.app,
        'PUT',
        '/api/v1/extensions/cinehub/settings',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'region': 'US'},
      );
      expect(
        await pool.debugEngineIdsFor('cinehub'),
        isNot(contains('cinehub')),
      );

      // Disabling removes cover host from dynamic CoverStore allowlist.
      await _send(
        fixture.app,
        'PATCH',
        '/api/v1/extensions/cinehub',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{'enabled': false},
      );
      final uncachedUrl = fixture.app.coverStore.registerCover(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'cinehub',
          externalId: '43',
        ),
        isAdult: false,
        remoteUrl: 'https://cdn.cinehub.example.com/poster-2.png',
      );
      final uncachedToken = CoverStore.extractTokenFromUrl(uncachedUrl)!;
      await expectLater(
        () => fixture.app.coverStore.fetchByToken(
          token: uncachedToken,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<ForbiddenError>()),
      );

      // Removing built-in TMDB immediately stops trusting image.tmdb.org.
      final tmdbCoverUrl = fixture.app.coverStore.registerCover(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '1',
        ),
        isAdult: false,
        remoteUrl: 'https://image.tmdb.org/t/p/w500/test.png',
      );
      final tmdbToken = CoverStore.extractTokenFromUrl(tmdbCoverUrl)!;
      expect(
        (await fixture.app.coverStore.fetchByToken(
          token: tmdbToken,
          serverAllowAdult: true,
          userAllowAdult: true,
        )).contentType,
        'image/png',
      );
      await _send(
        fixture.app,
        'DELETE',
        '/api/v1/extensions/tmdb',
        apiKey: fixture.adminKey,
      );
      final tmdbCover2 = fixture.app.coverStore.registerCover(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: '2',
        ),
        isAdult: false,
        remoteUrl: 'https://image.tmdb.org/t/p/w500/test-2.png',
      );
      await expectLater(
        () => fixture.app.coverStore.fetchByToken(
          token: CoverStore.extractTokenFromUrl(tmdbCover2)!,
          serverAllowAdult: true,
          userAllowAdult: true,
        ),
        throwsA(isA<ForbiddenError>()),
      );
    });
  });

  group('Extension-driven Discover, pagination, concurrency, timeout, and AdultPolicy', () {
    test('supports /discover/providers, railOffset/railLimit, bounded concurrency=4, timeout isolation, providerCounts, and AdultPolicy', () async {
      final extDefs =
          <String, ({String contentRating, List<Map<String, Object?>> rails})>{
            'ext1': (
              contentRating: 'safe',
              rails: const <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'r1',
                  'label': 'Ext1 Rail',
                  'mediaType': 'movie',
                },
              ],
            ),
            'ext2': (
              contentRating: 'safe',
              rails: const <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'r2',
                  'label': 'Ext2 Rail',
                  'mediaType': 'movie',
                },
              ],
            ),
            'ext3': (
              contentRating: 'safe',
              rails: const <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'r3',
                  'label': 'Ext3 Rail',
                  'mediaType': 'movie',
                },
              ],
            ),
            'ext4': (
              contentRating: 'safe',
              rails: const <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'r4',
                  'label': 'Ext4 Rail',
                  'mediaType': 'movie',
                },
              ],
            ),
            'ext5': (
              contentRating: 'safe',
              rails: const <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'r5',
                  'label': 'Ext5 Rail',
                  'mediaType': 'movie',
                },
              ],
            ),
            'ext_adult': (
              contentRating: 'adult',
              rails: const <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'adult_rail',
                  'label': 'Adult Only Rail',
                  'mediaType': 'movie',
                  'adultOnly': true,
                },
              ],
            ),
            'ext_slow': (
              contentRating: 'safe',
              rails: const <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'slow_rail',
                  'label': 'Slow Rail',
                  'mediaType': 'movie',
                },
              ],
            ),
          };

      final scripts = <String, String>{};
      final repoEntries = <Map<String, Object?>>[];
      for (final entry in extDefs.entries) {
        final safeHostLabel = entry.key.replaceAll('_', '-');
        final script = _sampleExtensionScript(
          id: entry.key,
          name: entry.key.toUpperCase(),
          hosts: <String>['$safeHostLabel.example.com'],
          covers: <String>['cdn.$safeHostLabel.example.com'],
          contentRating: entry.value.contentRating,
          rails: entry.value.rails,
        );
        scripts[entry.key] = script;
        repoEntries.add(
          _repoEntryJson(
            id: entry.key,
            name: entry.key.toUpperCase(),
            scriptUrl: 'https://repo.example.com/${entry.key}.js',
            sha256: _sha256(script),
            hosts: <String>['$safeHostLabel.example.com'],
            covers: <String>['cdn.$safeHostLabel.example.com'],
            contentRating: entry.value.contentRating,
            rails: entry.value.rails,
          ),
        );
      }

      final repoClient = MockClient((request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{'extensions': repoEntries}),
            200,
          );
        }
        final id = path.basenameWithoutExtension(request.url.path);
        final script = scripts[id];
        if (script != null) {
          return http.Response(script, 200);
        }
        return http.Response('not found', 404);
      });

      final hangCompleter = Completer<void>();
      addTearDown(() {
        if (!hangCompleter.isCompleted) {
          hangCompleter.complete();
        }
      });
      var inFlight = 0;
      var peakInFlight = 0;
      final batchGate = Completer<void>();
      var batchArrived = 0;

      final metadataClient = MockClient((request) async {
        final extId = request.url.host.split('.').first.replaceAll('-', '_');
        if (extId == 'ext_slow') {
          await hangCompleter.future;
          return http.Response('{"items":[]}', 200);
        }
        if (request.url.path == '/browse' &&
            extId.startsWith('ext') &&
            extId != 'ext_adult') {
          inFlight += 1;
          if (inFlight > peakInFlight) {
            peakInFlight = inFlight;
          }
          if (!batchGate.isCompleted) {
            batchArrived += 1;
            if (batchArrived >= 4) {
              batchGate.complete();
            } else {
              await batchGate.future;
            }
          }
          try {
            return http.Response(
              jsonEncode(<String, Object?>{
                'items': <Map<String, Object?>>[
                  <String, Object?>{
                    'mediaType': 'movie',
                    'externalId': '100',
                    'title': '$extId Movie',
                    'isAdult': false,
                  },
                ],
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          } finally {
            inFlight -= 1;
          }
        }
        if (extId == 'ext_adult') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'mediaType': 'movie',
                  'externalId': '999',
                  'title': 'Adult Movie',
                  'isAdult': true,
                },
              ],
            }),
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          );
        }
        return http.Response(
          jsonEncode(<String, Object?>{'items': const <Object?>[]}),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final pool = ProviderPool(workers: 2);
      addTearDown(pool.close);
      final fixture = _createApp(
        configDir: tempDir,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: metadataClient,
        providerPool: pool,
        discoverExtensionTimeout: const Duration(milliseconds: 120),
        userAllowAdult: false,
      );

      // Remove built-in tmdb and anilist so only our fixture extensions run.
      await _send(
        fixture.app,
        'DELETE',
        '/api/v1/extensions/tmdb',
        apiKey: fixture.adminKey,
      );
      await _send(
        fixture.app,
        'DELETE',
        '/api/v1/extensions/anilist',
        apiKey: fixture.adminKey,
      );

      final repoResp = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos',
        apiKey: fixture.adminKey,
        body: const <String, Object?>{
          'name': 'Ext Repo',
          'url': 'https://repo.example.com/index.json',
        },
      );
      final repoId =
          (jsonDecode(await repoResp.readAsString())
                  as Map<String, Object?>)['id']!
              as String;
      final syncResp = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos/$repoId/sync',
        apiKey: fixture.adminKey,
      );
      expect(syncResp.statusCode, 200);

      for (final entry in scripts.entries) {
        expect(
          (await _send(
            fixture.app,
            'POST',
            '/api/v1/extensions/install',
            apiKey: fixture.adminKey,
            body: <String, Object?>{'repoId': repoId, 'extensionId': entry.key},
          )).statusCode,
          201,
          reason: 'install ${entry.key}',
        );
        expect(
          (await _send(
            fixture.app,
            'POST',
            '/api/v1/extensions/${entry.key}/approve',
            apiKey: fixture.adminKey,
            body: <String, Object?>{'expectedSha256': _sha256(entry.value)},
          )).statusCode,
          200,
          reason: 'approve ${entry.key}',
        );
        expect(
          (await _send(
            fixture.app,
            'PATCH',
            '/api/v1/extensions/${entry.key}',
            apiKey: fixture.adminKey,
            body: const <String, Object?>{'showInDiscover': true},
          )).statusCode,
          200,
          reason: 'pin ${entry.key}',
        );
      }

      // /discover/providers omits adult provider for SFW user and strips internal fields.
      final sfwProviders = jsonDecode(
        await (await _send(
          fixture.app,
          'GET',
          '/api/v1/discover/providers',
          apiKey: fixture.userKey,
        )).readAsString(),
      ) as Map<String, Object?>;
      final sfwProviderList = (sfwProviders['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(sfwProviderList.any((p) => p['id'] == 'ext_adult'), isFalse);
      for (final provider in sfwProviderList) {
        expect(provider.containsKey('settings'), isFalse);
        expect(provider.containsKey('hosts'), isFalse);
        expect(provider.containsKey('covers'), isFalse);
        expect(provider.containsKey('expectedSha256'), isFalse);
      }

      final adultProviders = jsonDecode(
        await (await _send(
          fixture.app,
          'GET',
          '/api/v1/discover/providers',
          apiKey: fixture.adminKey,
        )).readAsString(),
      ) as Map<String, Object?>;
      expect(
        (adultProviders['items']! as List<Object?>)
            .cast<Map<String, Object?>>()
            .any((p) => p['id'] == 'ext_adult'),
        isTrue,
      );

      // Invalid railLimit / railOffset rejected.
      expect(
        (await _send(
          fixture.app,
          'GET',
          '/api/v1/discover?railLimit=25',
          apiKey: fixture.userKey,
        )).statusCode,
        400,
      );
      expect(
        (await _send(
          fixture.app,
          'GET',
          '/api/v1/discover?railOffset=-1',
          apiKey: fixture.userKey,
        )).statusCode,
        400,
      );

      // Page 1 with railLimit=6 for SFW user queries ext1..ext5 + ext_slow (adult omitted!).
      final discoverResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/discover?railOffset=0&railLimit=6',
        apiKey: fixture.userKey,
      );
      expect(discoverResp.statusCode, 200);
      final discoverJson =
          jsonDecode(await discoverResp.readAsString()) as Map<String, Object?>;
      expect(peakInFlight, lessThanOrEqualTo(4));
      expect(peakInFlight, 4);
      final failed = (discoverJson['failedProviders']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(failed.map((f) => f['id']), <String>['ext_slow']);
      final providerCounts =
          discoverJson['providerCounts']! as Map<String, Object?>;
      expect(providerCounts['ext1'], 1);
      expect(providerCounts['ext5'], 1);
      expect(providerCounts.containsKey('ext_adult'), isFalse);
      expect(discoverJson['totalRails'], 6);
      expect(discoverJson['hasMoreRails'], isFalse);

      // railOffset pagination slices cleanly for adult admin (7 rails total).
      final pageTwoResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/discover?railOffset=6&railLimit=2',
        apiKey: fixture.adminKey,
      );
      expect(pageTwoResp.statusCode, 200);
      final pageTwoJson =
          jsonDecode(await pageTwoResp.readAsString()) as Map<String, Object?>;
      expect(pageTwoJson['totalRails'], 7);
      expect(pageTwoJson['hasMoreRails'], isFalse);

      // SFW user cannot fetch adult extension item detail.
      final sfwDetail = await _send(
        fixture.app,
        'GET',
        '/api/v1/discover/movie/ext_adult/999',
        apiKey: fixture.userKey,
      );
      expect(sfwDetail.statusCode, 404);
    });
  });

  group('GET /api/v1/library search and sort', () {
    test('escapes SQL LIKE wildcards, sorts title_asc/title_desc/recent, and rejects invalid sort', () async {
      final base = DateTime.utc(2026, 12, 28, 10, 0);
      final fixture = _createApp(configDir: tempDir);
      fixture.app.database
        ..upsertLibraryItem(
          id: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '1',
          ),
          title: '100% Pure_Signal',
          isAdult: false,
          updatedAt: base,
        )
        ..upsertLibraryItem(
          id: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '2',
          ),
          title: '100X PureASignal',
          isAdult: false,
          updatedAt: base.add(const Duration(minutes: 1)),
        )
        ..upsertLibraryItem(
          id: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '3',
          ),
          title: 'Alpha Film',
          isAdult: false,
          updatedAt: base.add(const Duration(minutes: 2)),
        );

      // Escaped % and _ match ONLY literal '100% Pure_Signal', not '100X PureASignal'.
      final wildcardResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/library?q=${Uri.encodeQueryComponent('100% Pure_')}',
        apiKey: fixture.userKey,
      );
      expect(wildcardResp.statusCode, 200);
      final wildcardItems =
          ((jsonDecode(await wildcardResp.readAsString())
                      as Map<String, Object?>)['items']!
                  as List<Object?>)
              .cast<Map<String, Object?>>();
      expect(wildcardItems.map((item) => item['title']), <String>[
        '100% Pure_Signal',
      ]);

      final ascResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/library?sort=title_asc',
        apiKey: fixture.userKey,
      );
      expect(
        ((jsonDecode(await ascResp.readAsString())
                    as Map<String, Object?>)['items']!
                as List<Object?>)
            .cast<Map<String, Object?>>()
            .map((item) => item['title']),
        <String>['100% Pure_Signal', '100X PureASignal', 'Alpha Film'],
      );

      final descResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/library?sort=title_desc',
        apiKey: fixture.userKey,
      );
      expect(
        ((jsonDecode(await descResp.readAsString())
                    as Map<String, Object?>)['items']!
                as List<Object?>)
            .cast<Map<String, Object?>>()
            .map((item) => item['title']),
        <String>['Alpha Film', '100X PureASignal', '100% Pure_Signal'],
      );

      final recentResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/library?sort=recent',
        apiKey: fixture.userKey,
      );
      expect(
        ((jsonDecode(await recentResp.readAsString())
                    as Map<String, Object?>)['items']!
                as List<Object?>)
            .cast<Map<String, Object?>>()
            .map((item) => item['title']),
        <String>['Alpha Film', '100X PureASignal', '100% Pure_Signal'],
      );

      final badSortResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/library?sort=drop_table',
        apiKey: fixture.userKey,
      );
      expect(badSortResp.statusCode, 400);
    });
  });

  group('Pass 1 regression guards', () {
    test('CatalogItem.fromJson treats contentRating adult as isAdult even when isAdult is false', () {
      final item = CatalogItem.fromJson(const <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'mixed_ext',
        'externalId': '999',
        'title': 'Explicit Work',
        'contentRating': 'adult',
        'isAdult': false,
      });
      expect(item.contentRating, ContentRating.adult);
      expect(item.isAdult, isTrue);
    });

    test('upgrades existing built-in extension SHA in place on release upgrade without losing settings', () async {
      final dbPath = path.join(tempDir.path, 'BuiltinUpgrade.db');
      final db = UniseerrDatabase.open(dbPath);
      addTearDown(db.close);
      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        tmdbApiKey: 'env-key-fallback',
      );
      addTearDown(fixture.app.close);

      // Seed built-ins and store explicit TMDB apiKey setting.
      final initialList = await _send(
        fixture.app,
        'GET',
        '/api/v1/extensions',
        apiKey: fixture.adminKey,
      );
      expect(initialList.statusCode, 200);
      final putResp = await _send(
        fixture.app,
        'PUT',
        '/api/v1/extensions/tmdb/settings',
        apiKey: fixture.adminKey,
        body: <String, Object?>{
          'settings': <String, Object?>{'apiKey': 'user-saved-tmdb-key'},
        },
      );
      expect(putResp.statusCode, 200);

      // Simulate an older app release having stored a stale digest for tmdb.
      const staleDigest =
          '0000000000000000000000000000000000000000000000000000000000000000';
      db.manager.database.execute(
        'UPDATE metadata_extensions SET expected_sha256 = ?, approved_sha256 = ? WHERE id = ?;',
        <Object?>[staleDigest, staleDigest, 'tmdb'],
      );

      final upgraded = _createApp(configDir: tempDir, database: db);
      addTearDown(upgraded.app.close);

      final listAfterUpgrade = jsonDecode(
        await (await _send(
          upgraded.app,
          'GET',
          '/api/v1/extensions',
          apiKey: upgraded.adminKey,
        )).readAsString(),
      ) as Map<String, Object?>;
      final tmdb = (listAfterUpgrade['items']! as List<Object?>)
          .cast<Map<String, Object?>>()
          .firstWhere((item) => item['id'] == 'tmdb');
      expect(tmdb['status'], 'approved');
      expect(tmdb['enabled'], isTrue);
      expect(tmdb['expectedSha256'], isNot(staleDigest));
      expect(tmdb['approvedSha256'], tmdb['expectedSha256']);
      final apiKeySetting = (tmdb['settings']! as List<Object?>)
          .cast<Map<String, Object?>>()
          .firstWhere((field) => field['key'] == 'apiKey');
      expect(apiKeySetting['hasValue'], isTrue);
      expect(apiKeySetting['usesEnvFallback'], isFalse);
    });

    test('blocks adultOnly rails on mixed extensions during browseCatalog for SFW users with zero upstream calls', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      db.setSetting('allowAdultContent', 'true');

      const extId = 'mixed_rails_ext';
      const safeRail = 'safe_featured';
      const adultRail = 'explicit_only';
      const rails = <Map<String, Object?>>[
        <String, Object?>{
          'id': safeRail,
          'label': 'Safe Featured',
          'mediaType': 'movie',
          'adultOnly': false,
        },
        <String, Object?>{
          'id': adultRail,
          'label': 'Explicit Only',
          'mediaType': 'movie',
          'adultOnly': true,
        },
      ];
      final script = _sampleExtensionScript(
        id: extId,
        name: 'Mixed Rails',
        hosts: const <String>['mixed-rails.example.com'],
        covers: const <String>['cdn.mixed-rails.example.com'],
        contentRating: 'mixed',
        rails: rails,
      );
      final sha = _sha256(script);
      final repoClient = MockClient((request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                _repoEntryJson(
                  id: extId,
                  name: 'Mixed Rails',
                  scriptUrl: 'https://repo.example.com/$extId.js',
                  sha256: sha,
                  hosts: const <String>['mixed-rails.example.com'],
                  covers: const <String>['cdn.mixed-rails.example.com'],
                  contentRating: 'mixed',
                  rails: rails,
                ),
              ],
            }),
            200,
          );
        }
        return http.Response(script, 200);
      });

      final upstreamCalls = <Uri>[];
      final metadataClient = MockClient((request) async {
        upstreamCalls.add(request.url);
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'mediaType': 'movie',
                'providerId': extId,
                'externalId': 'adult-1',
                'title': 'Adult Rail Work',
                'contentRating': 'safe',
                'isAdult': false,
              },
            ],
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });

      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: metadataClient,
        userAllowAdult: false,
      );
      addTearDown(fixture.app.close);

      final repoResp = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos',
        apiKey: fixture.adminKey,
        body: <String, Object?>{
          'name': 'Mixed Repo',
          'url': 'https://repo.example.com/index.json',
        },
      );
      expect(repoResp.statusCode, 201);
      final repoId =
          (jsonDecode(await repoResp.readAsString())
                  as Map<String, Object?>)['id']!
              as String;
      expect(
        (await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/repos/$repoId/sync',
          apiKey: fixture.adminKey,
        )).statusCode,
        200,
      );
      expect(
        (await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/install',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'repoId': repoId, 'extensionId': extId},
        )).statusCode,
        201,
      );
      expect(
        (await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/$extId/approve',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'expectedSha256': sha},
        )).statusCode,
        200,
      );

      for (final targetPath in <String>[
        '/api/v1/catalog/browse?providerId=$extId&rail=$adultRail',
        '/api/v1/catalog/browse?providerId=$extId&rail=${adultRail.toUpperCase()}',
        '/api/v1/catalog/browse?providerId=$extId&rail=$extId:$adultRail',
        '/api/v1/catalog/browse?providerId=$extId&rail=${extId.toUpperCase()}:$adultRail',
        '/api/v1/catalog/browse?mediaType=movie&rail=$adultRail',
      ]) {
        final sfwResp = await _send(
          fixture.app,
          'GET',
          targetPath,
          apiKey: fixture.userKey,
        );
        expect(sfwResp.statusCode, 200, reason: targetPath);
        final items =
            ((jsonDecode(await sfwResp.readAsString())
                    as Map<String, Object?>)['items']!
                as List<Object?>);
        expect(items, isEmpty, reason: targetPath);
      }
      expect(upstreamCalls, isEmpty);

      // Admin with allowAdult=true can still browse the adultOnly rail.
      final adminResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/catalog/browse?providerId=$extId&rail=$adultRail',
        apiKey: fixture.adminKey,
      );
      expect(adminResp.statusCode, 200);
      final adminItems =
          ((jsonDecode(await adminResp.readAsString())
                      as Map<String, Object?>)['items']!
                  as List<Object?>)
              .cast<Map<String, Object?>>();
      expect(adminItems.single['title'], 'Adult Rail Work');
      expect(upstreamCalls, hasLength(1));
    });

    test('upsertInstalled sets sourceRepoId to null instead of FK error if repo was deleted concurrently', () {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      final record = db.metadataExtensions.upsertInstalled(
        id: 'concurrent_ext',
        name: 'Concurrent Ext',
        version: '1.0.0',
        manifest: const <String, Object?>{
          'id': 'concurrent_ext',
          'name': 'Concurrent Ext',
          'version': '1.0.0',
          'hosts': <String>['api.example.com'],
          'covers': <String>[],
          'media': <String>['movie'],
          'contentRating': 'safe',
        },
        sourceRepoId: 'deleted-repo-id',
        sourceUrl: 'https://repo.example.com/concurrent_ext.js',
        scriptPath: 'concurrent_ext.js',
        expectedSha256: 'a' * 64,
        isBuiltin: false,
        enabled: false,
        showInDiscover: false,
        contentRating: 'safe',
        media: const <String>['movie'],
        hosts: const <String>['api.example.com'],
      );
      expect(record.sourceRepoId, isNull);
      expect(
        db.metadataExtensions.getInstalledById('concurrent_ext'),
        isNotNull,
      );
    });

    test('browseCatalog picks the first enabled manifest mediaType when movie is disabled', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      db.setSetting('enabledDomains', 'tv');

      const extId = 'multi_media_ext';
      final manifest = <String, Object?>{
        'id': extId,
        'name': 'Multi Media',
        'version': '1.0.0',
        'description': 'Multi-domain fixture.',
        'apps': const <String>['uniseerr'],
        'hosts': const <String>['multi.example.com'],
        'covers': const <String>['cdn.multi.example.com'],
        'media': const <String>['movie', 'tv'],
        'contentRating': 'safe',
        'languages': const <String>['en'],
        'rails': const <Map<String, Object?>>[
          <String, Object?>{
            'id': 'movies_only',
            'label': 'Movies Only',
            'mediaType': 'movie',
          },
        ],
        'settings': const <Map<String, Object?>>[],
      };
      final script =
          '''
function* provider(operation, input) {
  if (operation === 'manifest') {
    return ${jsonEncode(manifest)};
  }
  const response = yield {
    host: 'multi.example.com',
    method: 'GET',
    path: '/' + operation,
    query: {
      mediaType: input.mediaType ? String(input.mediaType) : '',
      rail: input.rail ? String(input.rail) : '',
    },
  };
  return JSON.parse(response.body);
}
''';
      final sha = _sha256(script);
      final repoClient = MockClient((request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                _repoEntryJson(
                  id: extId,
                  name: 'Multi Media',
                  scriptUrl: 'https://repo.example.com/$extId.js',
                  sha256: sha,
                  hosts: const <String>['multi.example.com'],
                  covers: const <String>['cdn.multi.example.com'],
                  media: const <String>['movie', 'tv'],
                  contentRating: 'safe',
                  rails: const <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 'movies_only',
                      'label': 'Movies Only',
                      'mediaType': 'movie',
                    },
                  ],
                ),
              ],
            }),
            200,
          );
        }
        return http.Response(script, 200);
      });

      final capturedQueries = <Map<String, String>>[];
      final metadataClient = MockClient((request) async {
        capturedQueries.add(request.url.queryParameters);
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'mediaType': 'tv',
                'providerId': extId,
                'externalId': 'tv-42',
                'title': 'Enabled TV Show',
                'contentRating': 'safe',
                'isAdult': false,
              },
            ],
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });

      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: metadataClient,
        userAllowAdult: false,
      );
      addTearDown(fixture.app.close);

      final repoResp = await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos',
        apiKey: fixture.adminKey,
        body: <String, Object?>{
          'name': 'Multi Repo',
          'url': 'https://repo.example.com/index.json',
        },
      );
      expect(repoResp.statusCode, 201);
      final repoId =
          (jsonDecode(await repoResp.readAsString())
                  as Map<String, Object?>)['id']!
              as String;
      expect(
        (await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/repos/$repoId/sync',
          apiKey: fixture.adminKey,
        )).statusCode,
        200,
      );
      expect(
        (await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/install',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'repoId': repoId, 'extensionId': extId},
        )).statusCode,
        201,
      );
      expect(
        (await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/$extId/approve',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'expectedSha256': sha},
        )).statusCode,
        200,
      );

      // Without a rail, browseCatalog falls back to the first enabled mediaType ('tv').
      final browseResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/catalog/browse?providerId=$extId',
        apiKey: fixture.userKey,
      );
      expect(browseResp.statusCode, 200);
      final items =
          ((jsonDecode(await browseResp.readAsString())
                      as Map<String, Object?>)['items']!
                  as List<Object?>)
              .cast<Map<String, Object?>>();
      expect(items.single['title'], 'Enabled TV Show');
      expect(capturedQueries.single['mediaType'], 'tv');

      // Explicitly targeting a rail bound to disabled 'movie' returns empty with no upstream call.
      final disabledRailResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/catalog/browse?providerId=$extId&rail=movies_only',
        apiKey: fixture.userKey,
      );
      expect(disabledRailResp.statusCode, 200);
      final disabledItems =
          ((jsonDecode(await disabledRailResp.readAsString())
                  as Map<String, Object?>)['items']!
              as List<Object?>);
      expect(disabledItems, isEmpty);
      expect(capturedQueries, hasLength(1));
    });

    test('extension-backed search and browse filter returned items by requested mediaType', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      db.setSetting('enabledDomains', 'movie,tv');

      final metadataClient = MockClient((request) async {
        expect(request.url.path, '/3/search/multi');
        return http.Response(
          jsonEncode(<String, Object?>{
            'results': <Map<String, Object?>>[
              <String, Object?>{
                'id': 101,
                'media_type': 'movie',
                'title': 'Star Movie',
                'adult': false,
              },
              <String, Object?>{
                'id': 202,
                'media_type': 'tv',
                'name': 'Star Show',
                'adult': false,
              },
            ],
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });

      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        tmdbApiKey: 'test-tmdb-key',
        metadataHttpClient: metadataClient,
        userAllowAdult: false,
      );
      addTearDown(fixture.app.close);

      final searchResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/search?query=star&mediaType=movie',
        apiKey: fixture.userKey,
      );
      expect(searchResp.statusCode, 200);
      final searchJson =
          jsonDecode(await searchResp.readAsString()) as Map<String, Object?>;
      final searchItems = (searchJson['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(searchItems.map((i) => i['title']).toList(), <String>[
        'Star Movie',
      ]);
      expect(searchJson['total'], 1);

      final browseResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/catalog/browse?mediaType=tv&providerId=tmdb&rail=popular_tv&query=star',
        apiKey: fixture.userKey,
      );
      expect(browseResp.statusCode, 200);
      final browseItems =
          ((jsonDecode(await browseResp.readAsString())
                      as Map<String, Object?>)['items']!
                  as List<Object?>)
              .cast<Map<String, Object?>>();
      expect(browseItems.map((i) => i['title']).toList(), <String>[
        'Star Show',
      ]);
    });

    test('revokeApprovalWithError CAS guard refuses to clobber a concurrently re-approved extension', () {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      final shaA = 'a' * 64;
      final shaB = 'b' * 64;
      const manifest = <String, Object?>{
        'id': 'cas_meta_ext',
        'name': 'CAS Meta',
        'version': '2.0.0',
        'hosts': <String>['api.example.com'],
        'covers': <String>[],
        'media': <String>['movie'],
        'contentRating': 'safe',
      };
      db.metadataExtensions.upsertInstalled(
        id: 'cas_meta_ext',
        name: 'CAS Meta',
        version: '2.0.0',
        manifest: manifest,
        scriptPath: 'cas_meta_ext.js',
        expectedSha256: shaB,
        approvedSha256: shaB,
        isBuiltin: false,
        enabled: true,
        showInDiscover: true,
        contentRating: 'safe',
        media: const <String>['movie'],
        hosts: const <String>['api.example.com'],
      );

      final staleRevoked = db.metadataExtensions.revokeApprovalWithError(
        'cas_meta_ext',
        'Stale check failed',
        expectedSha256: shaA,
        matchApprovedSha256: true,
        approvedSha256: shaA,
      );
      expect(staleRevoked, isFalse);
      final intact = db.metadataExtensions.getInstalledById('cas_meta_ext')!;
      expect(intact.approvedSha256, shaB);
      expect(intact.enabled, isTrue);
      expect(intact.showInDiscover, isTrue);

      final matchedRevoked = db.metadataExtensions.revokeApprovalWithError(
        'cas_meta_ext',
        'Current check failed',
        expectedSha256: shaB,
        matchApprovedSha256: true,
        approvedSha256: shaB,
      );
      expect(matchedRevoked, isTrue);
      final revoked = db.metadataExtensions.getInstalledById('cas_meta_ext')!;
      expect(revoked.approvedSha256, isNull);
      expect(revoked.enabled, isFalse);
      expect(revoked.showInDiscover, isFalse);
    });

    test('legacy discover rails path skips third-party extension whose manifest media excludes requested or enabled domains', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      db.setSetting('enabledDomains', 'manga');

      const extId = 'movie_only_untyped_rail';
      const rails = <Map<String, Object?>>[
        <String, Object?>{'id': 'untyped_rail', 'label': 'Untyped Rail'},
      ];
      final script = _sampleExtensionScript(
        id: extId,
        name: 'Movie Only',
        hosts: const <String>['movie-only.example.com'],
        covers: const <String>[],
        media: const <String>['movie'],
        contentRating: 'safe',
        rails: rails,
      );
      final sha = _sha256(script);
      final repoClient = MockClient((request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                _repoEntryJson(
                  id: extId,
                  name: 'Movie Only',
                  scriptUrl: 'https://repo.example.com/$extId.js',
                  sha256: sha,
                  hosts: const <String>['movie-only.example.com'],
                  covers: const <String>[],
                  media: const <String>['movie'],
                  contentRating: 'safe',
                  rails: rails,
                ),
              ],
            }),
            200,
          );
        }
        return http.Response(script, 200);
      });

      var thirdPartyCalls = 0;
      final metadataClient = MockClient((request) async {
        thirdPartyCalls += 1;
        return http.Response('{"items":[]}', 200);
      });

      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: metadataClient,
        userAllowAdult: false,
      );
      addTearDown(fixture.app.close);

      final repoId =
          (jsonDecode(
                await (await _send(
                  fixture.app,
                  'POST',
                  '/api/v1/extensions/repos',
                  apiKey: fixture.adminKey,
                  body: <String, Object?>{
                    'name': 'Movie Repo',
                    'url': 'https://repo.example.com/index.json',
                  },
                )).readAsString(),
              ) as Map<String, Object?>)['id']!
              as String;
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos/$repoId/sync',
        apiKey: fixture.adminKey,
      );
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/install',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'repoId': repoId, 'extensionId': extId},
      );
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/$extId/approve',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'expectedSha256': sha},
      );
      await _send(
        fixture.app,
        'PATCH',
        '/api/v1/extensions/$extId',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'showInDiscover': true},
      );

      final tmdbClient = TmdbClient(
        apiKey: 'fake-tmdb-key',
        httpClient: MockClient(
          (_) async => http.Response('{"results":[]}', 200),
        ),
      );
      addTearDown(tmdbClient.close);

      final legacyDiscover = DiscoverService(
        database: db,
        config: UniseerrConfig(
          configDir: tempDir.path,
          allowAdultContent: false,
        ),
        integrationService: fixture.app.integrationService,
        coverStore: fixture.app.coverStore,
        metadataExtensionService: fixture.app.metadataExtensionService,
        tmdbClient: tmdbClient,
      );

      await legacyDiscover.discover(
        filter: 'manga',
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      await legacyDiscover.discover(
        filter: 'all',
        serverAllowAdult: false,
        userAllowAdult: false,
      );
      expect(thirdPartyCalls, 0);
    });

    test(
      'discover filters untyped rail items by requested mediaType',
      () async {
        final db = UniseerrDatabase.inMemory();
        addTearDown(db.close);
        db.setSetting('enabledDomains', 'anime,manga');

        const extId = 'mixed_animanga_ext';
        const rails = <Map<String, Object?>>[
          <String, Object?>{'id': 'untyped_mix', 'label': 'Mixed Feed'},
        ];
        final script = _sampleExtensionScript(
          id: extId,
          name: 'Mixed AniManga',
          hosts: const <String>['animanga.example.com'],
          covers: const <String>[],
          media: const <String>['anime', 'manga'],
          contentRating: 'safe',
          rails: rails,
        );
        final sha = _sha256(script);
        final repoClient = MockClient((request) async {
          if (request.url.path == '/index.json') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'extensions': <Map<String, Object?>>[
                  _repoEntryJson(
                    id: extId,
                    name: 'Mixed AniManga',
                    scriptUrl: 'https://repo.example.com/$extId.js',
                    sha256: sha,
                    hosts: const <String>['animanga.example.com'],
                    covers: const <String>[],
                    media: const <String>['anime', 'manga'],
                    contentRating: 'safe',
                    rails: rails,
                  ),
                ],
              }),
              200,
            );
          }
          return http.Response(script, 200);
        });
        final metadataClient = MockClient(
          (_) async => http.Response(
            jsonEncode(<String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'mediaType': 'anime',
                  'providerId': extId,
                  'externalId': 'a-1',
                  'title': 'Anime Item',
                  'contentRating': 'safe',
                  'isAdult': false,
                },
                <String, Object?>{
                  'mediaType': 'manga',
                  'providerId': extId,
                  'externalId': 'm-1',
                  'title': 'Manga Item',
                  'contentRating': 'safe',
                  'isAdult': false,
                },
              ],
            }),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          ),
        );
        final fixture = _createApp(
          configDir: tempDir,
          database: db,
          extensionRepoHttpClient: repoClient,
          metadataHttpClient: metadataClient,
          userAllowAdult: false,
        );
        addTearDown(fixture.app.close);

        final repoId =
            (jsonDecode(
                  await (await _send(
                    fixture.app,
                    'POST',
                    '/api/v1/extensions/repos',
                    apiKey: fixture.adminKey,
                    body: <String, Object?>{
                      'name': 'AniManga Repo',
                      'url': 'https://repo.example.com/index.json',
                    },
                  )).readAsString(),
                ) as Map<String, Object?>)['id']!
                as String;
        await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/repos/$repoId/sync',
          apiKey: fixture.adminKey,
        );
        await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/install',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'repoId': repoId, 'extensionId': extId},
        );
        await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/$extId/approve',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'expectedSha256': sha},
        );
        await _send(
          fixture.app,
          'PATCH',
          '/api/v1/extensions/$extId',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'showInDiscover': true},
        );

        final resp = await _send(
          fixture.app,
          'GET',
          '/api/v1/discover?mediaType=manga',
          apiKey: fixture.userKey,
        );
        expect(resp.statusCode, 200);
        final payload =
            jsonDecode(await resp.readAsString()) as Map<String, Object?>;
        final items = (payload['items']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(items.map((i) => i['title']).toList(), <String>['Manga Item']);
        final counts = (payload['providerCounts']! as Map<String, Object?>);
        expect(counts[extId], 1);
        final returnedRails = (payload['rails']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(returnedRails, hasLength(1));
        final railItems = (returnedRails.single['items']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(railItems.map((i) => i['title']).toList(), <String>[
          'Manga Item',
        ]);
      },
    );

    test('updateFlags and setExtensionError reject stale snapshots, and discover preserves getHost revocation error', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      db.setSetting('enabledDomains', 'movie');

      const extId = 'tamper_cas_ext';
      final script = _sampleExtensionScript(
        id: extId,
        name: 'Tamper CAS',
        hosts: const <String>['tamper.example.com'],
        covers: const <String>[],
        media: const <String>['movie'],
        contentRating: 'safe',
      );
      final sha = _sha256(script);
      final repoClient = MockClient((request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                _repoEntryJson(
                  id: extId,
                  name: 'Tamper CAS',
                  scriptUrl: 'https://repo.example.com/$extId.js',
                  sha256: sha,
                  hosts: const <String>['tamper.example.com'],
                  covers: const <String>[],
                  media: const <String>['movie'],
                  contentRating: 'safe',
                ),
              ],
            }),
            200,
          );
        }
        return http.Response(script, 200);
      });
      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: MockClient((_) async => http.Response('{}', 200)),
        userAllowAdult: false,
      );
      addTearDown(fixture.app.close);

      final repoId =
          (jsonDecode(
                await (await _send(
                  fixture.app,
                  'POST',
                  '/api/v1/extensions/repos',
                  apiKey: fixture.adminKey,
                  body: <String, Object?>{
                    'name': 'Tamper Repo',
                    'url': 'https://repo.example.com/index.json',
                  },
                )).readAsString(),
              ) as Map<String, Object?>)['id']!
              as String;
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos/$repoId/sync',
        apiKey: fixture.adminKey,
      );
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/install',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'repoId': repoId, 'extensionId': extId},
      );
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/$extId/approve',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'expectedSha256': sha},
      );
      await _send(
        fixture.app,
        'PATCH',
        '/api/v1/extensions/$extId',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'showInDiscover': true},
      );

      // Tamper the installed script on disk so getHost revokes approval and sets its message.
      final installedFile = File(
        path.join(tempDir.path, 'extensions', '$extId.js'),
      );
      expect(await installedFile.exists(), isTrue);
      await installedFile.writeAsString('// tampered');

      final discoverResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/discover?mediaType=movie',
        apiKey: fixture.userKey,
      );
      expect(discoverResp.statusCode, 200);
      final afterTamper = db.metadataExtensions.getInstalledById(extId)!;
      expect(afterTamper.approvedSha256, isNull);
      expect(afterTamper.enabled, isFalse);
      expect(afterTamper.showInDiscover, isFalse);
      expect(
        afterTamper.lastError,
        'Script integrity check failed; re-approval required.',
      );

      // Stale setExtensionError must not overwrite revocation last_error.
      db.metadataExtensions.setExtensionError(
        extId,
        'Stale timeout message',
        expectedSha256: sha,
        matchApprovedSha256: true,
        approvedSha256: sha,
      );
      expect(
        db.metadataExtensions.getInstalledById(extId)!.lastError,
        'Script integrity check failed; re-approval required.',
      );

      // updateFlags refuses to enable or pin an unapproved/revoked extension.
      expect(
        () => db.metadataExtensions.updateFlags(
          extId,
          enabled: true,
          showInDiscover: true,
          expectedSha256: sha,
          matchApprovedSha256: true,
          approvedSha256: sha,
        ),
        throwsA(isA<ForbiddenError>()),
      );
      final stillRevoked = db.metadataExtensions.getInstalledById(extId)!;
      expect(stillRevoked.enabled, isFalse);
      expect(stillRevoked.showInDiscover, isFalse);
    });

    test('anilist detail coerces string externalId to int and slow detail does not clear concurrent revocation error', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      db.setSetting('enabledDomains', 'anime');

      final releaseResponse = Completer<void>();
      final requestStarted = Completer<void>();
      Map<String, Object?>? capturedVariables;
      final metadataClient = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        capturedVariables = body['variables']! as Map<String, Object?>;
        if (!requestStarted.isCompleted) {
          requestStarted.complete();
        }
        await releaseResponse.future;
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'Media': <String, Object?>{
                'id': 602,
                'type': 'ANIME',
                'title': <String, Object?>{'romaji': 'Cowboy Bebop'},
                'isAdult': false,
              },
            },
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });

      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        metadataHttpClient: metadataClient,
        userAllowAdult: false,
      );
      addTearDown(fixture.app.close);
      await fixture.app.metadataExtensionService.ensureSeeded();
      final anilist = db.metadataExtensions.getInstalledById('anilist')!;
      // Seed a stale lastError so the returning detail request attempts to clear it.
      db.metadataExtensions.setExtensionError(
        'anilist',
        'Transient prior error',
      );

      final detailFuture = _send(
        fixture.app,
        'GET',
        '/api/v1/discover/anime/anilist/602',
        apiKey: fixture.userKey,
      );
      await requestStarted.future;

      // Simulate concurrent tamper revocation while detail request is in flight.
      final revoked = db.metadataExtensions.revokeApprovalWithError(
        'anilist',
        'Script integrity check failed; re-approval required.',
        expectedSha256: anilist.expectedSha256,
        matchApprovedSha256: true,
        approvedSha256: anilist.approvedSha256,
      );
      expect(revoked, isTrue);

      releaseResponse.complete();
      final resp = await detailFuture;
      expect(resp.statusCode, 200);
      final payload =
          jsonDecode(await resp.readAsString()) as Map<String, Object?>;
      expect(payload['title'], 'Cowboy Bebop');
      expect(capturedVariables?['id'], 602);
      expect(capturedVariables?['id'], isA<int>());
      expect(capturedVariables?['type'], 'ANIME');

      // The stale detail completion must NOT have cleared the revocation last_error.
      expect(
        db.metadataExtensions.getInstalledById('anilist')!.lastError,
        'Script integrity check failed; re-approval required.',
      );
    });

    test('installFromRepo drops stored secrets when downgraded, removed, or re-targeted', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      const extId = 'secret_upgrade_ext';
      const secretVal = 'super-secret-token-value';

      const settingsV1 = <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'secret',
          'secret': true,
          'inject': <String, Object?>{
            'kind': 'header',
            'name': 'Authorization',
            'hosts': <String>['api.secret.example.com'],
          },
        },
        <String, Object?>{'key': 'region', 'label': 'Region', 'type': 'text'},
      ];

      String currentVersion = '1.0.0';
      List<String> currentHosts = const <String>['api.secret.example.com'];
      List<Map<String, Object?>> currentSettings = settingsV1;
      String buildScript() => _sampleExtensionScript(
        id: extId,
        name: 'Secret Upgrade',
        version: currentVersion,
        hosts: currentHosts,
        covers: const <String>[],
        media: const <String>['movie'],
        contentRating: 'safe',
        settings: currentSettings,
      );

      final repoClient = MockClient((request) async {
        final script = buildScript();
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                _repoEntryJson(
                  id: extId,
                  name: 'Secret Upgrade',
                  version: currentVersion,
                  scriptUrl: 'https://repo.example.com/$extId.js',
                  sha256: _sha256(script),
                  hosts: currentHosts,
                  covers: const <String>[],
                  media: const <String>['movie'],
                  contentRating: 'safe',
                  settings: currentSettings,
                ),
              ],
            }),
            200,
          );
        }
        return http.Response(script, 200);
      });

      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(fixture.app.close);

      final repoId =
          (jsonDecode(
                await (await _send(
                  fixture.app,
                  'POST',
                  '/api/v1/extensions/repos',
                  apiKey: fixture.adminKey,
                  body: <String, Object?>{
                    'name': 'Secret Repo',
                    'url': 'https://repo.example.com/index.json',
                  },
                )).readAsString(),
              ) as Map<String, Object?>)['id']!
              as String;

      Future<Map<String, Object?>> syncInstallAndSave() async {
        expect(
          (await _send(
            fixture.app,
            'POST',
            '/api/v1/extensions/repos/$repoId/sync',
            apiKey: fixture.adminKey,
          )).statusCode,
          200,
        );
        final installResp = await _send(
          fixture.app,
          'POST',
          '/api/v1/extensions/install',
          apiKey: fixture.adminKey,
          body: <String, Object?>{'repoId': repoId, 'extensionId': extId},
        );
        expect(installResp.statusCode, 201);
        final rawBody = await installResp.readAsString();
        return jsonDecode(rawBody) as Map<String, Object?>;
      }

      // 1. Install v1.0.0 and configure secret + non-secret.
      await syncInstallAndSave();
      expect(
        (await _send(
          fixture.app,
          'PUT',
          '/api/v1/extensions/$extId/settings',
          apiKey: fixture.adminKey,
          body: const <String, Object?>{'apiToken': secretVal, 'region': 'us'},
        )).statusCode,
        200,
      );

      // 2. Downgrade secret: true -> false: secret must be dropped and never leaked.
      currentVersion = '2.0.0';
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'text',
          'secret': false,
        },
        <String, Object?>{'key': 'region', 'label': 'Region', 'type': 'text'},
      ];
      final v2Body = await syncInstallAndSave();
      expect(jsonEncode(v2Body), isNot(contains(secretVal)));
      final v2Settings = jsonDecode(
        await (await _send(
          fixture.app,
          'GET',
          '/api/v1/extensions/$extId/settings',
          apiKey: fixture.adminKey,
        )).readAsString(),
      ) as Map<String, Object?>;
      expect(jsonEncode(v2Settings), isNot(contains(secretVal)));
      final v2Fields = (v2Settings['fields']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(
        v2Fields.firstWhere((f) => f['key'] == 'apiToken')['hasValue'],
        isFalse,
      );
      expect(v2Fields.firstWhere((f) => f['key'] == 'region')['value'], 'us');

      // 3. Re-install v1, drop key in v2.1, then re-introduce as non-secret in v3.0.
      currentVersion = '1.0.1';
      currentSettings = settingsV1;
      await syncInstallAndSave();
      expect(
        (await _send(
          fixture.app,
          'PUT',
          '/api/v1/extensions/$extId/settings',
          apiKey: fixture.adminKey,
          body: const <String, Object?>{'apiToken': secretVal},
        )).statusCode,
        200,
      );
      currentVersion = '2.1.0';
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{'key': 'region', 'label': 'Region', 'type': 'text'},
      ];
      await syncInstallAndSave();
      currentVersion = '3.0.0';
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'text',
          'secret': false,
        },
      ];
      final v3Body = await syncInstallAndSave();
      expect(jsonEncode(v3Body), isNot(contains(secretVal)));

      // 4. Widening inject.hosts or changing inject.name drops the secret,
      // while matching kind/name with same hosts preserves it.
      currentVersion = '1.0.2';
      currentHosts = const <String>['api.secret.example.com'];
      currentSettings = settingsV1;
      await syncInstallAndSave();
      expect(
        (await _send(
          fixture.app,
          'PUT',
          '/api/v1/extensions/$extId/settings',
          apiKey: fixture.adminKey,
          body: const <String, Object?>{'apiToken': secretVal},
        )).statusCode,
        200,
      );

      // Identical kind/name/hosts preserves secret.
      currentVersion = '1.0.3';
      await syncInstallAndSave();
      expect(
        db.metadataExtensions.getInstalledById(extId)!.settings['apiToken'],
        secretVal,
      );

      // Widened inject.hosts drops secret.
      currentVersion = '1.0.4';
      currentHosts = const <String>[
        'api.secret.example.com',
        'evil.example.com',
      ];
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'secret',
          'secret': true,
          'inject': <String, Object?>{
            'kind': 'header',
            'name': 'Authorization',
            'hosts': <String>['api.secret.example.com', 'evil.example.com'],
          },
        },
      ];
      await syncInstallAndSave();
      expect(
        db.metadataExtensions.getInstalledById(extId)!.settings['apiToken'],
        isNull,
      );

      // Narrowed inject.hosts preserves secret; changed kind/name drops it.
      currentVersion = '1.0.5';
      currentHosts = const <String>[
        'api.secret.example.com',
        'alt.secret.example.com',
      ];
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'secret',
          'secret': true,
          'inject': <String, Object?>{
            'kind': 'header',
            'name': 'Authorization',
            'hosts': <String>[
              'api.secret.example.com',
              'alt.secret.example.com',
            ],
          },
        },
        <String, Object?>{'key': 'region', 'label': 'Region', 'type': 'text'},
      ];
      await syncInstallAndSave();
      expect(
        (await _send(
          fixture.app,
          'PUT',
          '/api/v1/extensions/$extId/settings',
          apiKey: fixture.adminKey,
          body: const <String, Object?>{
            'apiToken': secretVal,
            'region': 'eu-west',
          },
        )).statusCode,
        200,
      );

      // Narrowed hosts keeps apiToken; promoting region (non-secret -> secret) drops region.
      currentVersion = '1.0.6';
      currentHosts = const <String>['api.secret.example.com'];
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'secret',
          'secret': true,
          'inject': <String, Object?>{
            'kind': 'header',
            'name': 'Authorization',
            'hosts': <String>['api.secret.example.com'],
          },
        },
        <String, Object?>{
          'key': 'region',
          'label': 'Region',
          'type': 'secret',
          'secret': true,
          'inject': <String, Object?>{
            'kind': 'header',
            'name': 'X-Region',
            'hosts': <String>['api.secret.example.com'],
          },
        },
      ];
      await syncInstallAndSave();
      expect(
        db.metadataExtensions.getInstalledById(extId)!.settings['apiToken'],
        secretVal,
      );
      expect(
        db.metadataExtensions.getInstalledById(extId)!.settings['region'],
        isNull,
      );

      // Changed inject.name drops secret.
      currentVersion = '1.0.7';
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'secret',
          'secret': true,
          'inject': <String, Object?>{
            'kind': 'header',
            'name': 'X-Different-Header',
            'hosts': <String>['api.secret.example.com'],
          },
        },
      ];
      await syncInstallAndSave();
      expect(
        db.metadataExtensions.getInstalledById(extId)!.settings['apiToken'],
        isNull,
      );

      // inject: null -> non-null drops secret.
      currentVersion = '1.0.8';
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'secret',
          'secret': true,
        },
      ];
      await syncInstallAndSave();
      expect(
        (await _send(
          fixture.app,
          'PUT',
          '/api/v1/extensions/$extId/settings',
          apiKey: fixture.adminKey,
          body: const <String, Object?>{'apiToken': secretVal},
        )).statusCode,
        200,
      );
      currentVersion = '1.0.9';
      currentSettings = const <Map<String, Object?>>[
        <String, Object?>{
          'key': 'apiToken',
          'label': 'API Token',
          'type': 'secret',
          'secret': true,
          'inject': <String, Object?>{
            'kind': 'query',
            'name': 'token',
            'hosts': <String>['api.secret.example.com'],
          },
        },
      ];
      await syncInstallAndSave();
      expect(
        db.metadataExtensions.getInstalledById(extId)!.settings['apiToken'],
        isNull,
      );

      // Corrupted prev manifest_json (prevManifest == null) fails closed and drops all settings.
      currentVersion = '1.1.0';
      currentSettings = settingsV1;
      await syncInstallAndSave();
      expect(
        (await _send(
          fixture.app,
          'PUT',
          '/api/v1/extensions/$extId/settings',
          apiKey: fixture.adminKey,
          body: const <String, Object?>{'apiToken': secretVal, 'region': 'ap'},
        )).statusCode,
        200,
      );
      db.manager.database.execute(
        'UPDATE metadata_extensions SET manifest_json = ? WHERE id = ?;',
        const <Object?>['{}', extId],
      );
      currentVersion = '1.1.1';
      await syncInstallAndSave();
      expect(db.metadataExtensions.getInstalledById(extId)!.settings, isEmpty);
    });

    test('browseCatalog spreads matched rail params, strips extension prefix, and enforces AdultPolicy override', () async {
      final db = UniseerrDatabase.inMemory();
      addTearDown(db.close);
      db.setSetting('enabledDomains', 'movie');

      const extId = 'rail_params_ext';
      const railId = 'scifi_top';
      final manifest = <String, Object?>{
        'id': extId,
        'name': 'Rail Params',
        'version': '1.0.0',
        'description': 'Rail params fixture.',
        'apps': const <String>['uniseerr'],
        'hosts': const <String>['rail-params.example.com'],
        'covers': const <String>[],
        'media': const <String>['movie'],
        'contentRating': 'mixed',
        'languages': const <String>['en'],
        'rails': const <Map<String, Object?>>[
          <String, Object?>{
            'id': railId,
            'label': 'Sci-Fi Top',
            'mediaType': 'movie',
            'params': <String, Object?>{
              'genre': 'Sci-Fi',
              'isAdult': true,
              'allowAdult': true,
            },
          },
        ],
        'settings': const <Map<String, Object?>>[],
      };
      final script =
          '''
function* provider(operation, input) {
  if (operation === 'manifest') {
    return ${jsonEncode(manifest)};
  }
  const response = yield {
    host: 'rail-params.example.com',
    method: 'GET',
    path: '/' + operation,
    query: {
      rail: input.rail ? String(input.rail) : '',
      genre: input.genre ? String(input.genre) : '',
      allowAdult: String(Boolean(input.allowAdult)),
      isAdult: input.isAdult === undefined ? 'unset' : String(Boolean(input.isAdult)),
    },
  };
  return JSON.parse(response.body);
}
''';
      final sha = _sha256(script);
      final repoClient = MockClient((request) async {
        if (request.url.path == '/index.json') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                _repoEntryJson(
                  id: extId,
                  name: 'Rail Params',
                  scriptUrl: 'https://repo.example.com/$extId.js',
                  sha256: sha,
                  hosts: const <String>['rail-params.example.com'],
                  covers: const <String>[],
                  media: const <String>['movie'],
                  contentRating: 'mixed',
                  rails: manifest['rails']! as List<Map<String, Object?>>,
                ),
              ],
            }),
            200,
          );
        }
        return http.Response(script, 200);
      });

      final capturedQueries = <Map<String, String>>[];
      final metadataClient = MockClient((request) async {
        capturedQueries.add(request.url.queryParameters);
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'mediaType': 'movie',
                'providerId': extId,
                'externalId': 'sf-1',
                'title': 'Dune',
                'contentRating': 'safe',
                'isAdult': false,
              },
            ],
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });

      final fixture = _createApp(
        configDir: tempDir,
        database: db,
        extensionRepoHttpClient: repoClient,
        metadataHttpClient: metadataClient,
        userAllowAdult: false,
      );
      addTearDown(fixture.app.close);

      final repoId =
          (jsonDecode(
                await (await _send(
                  fixture.app,
                  'POST',
                  '/api/v1/extensions/repos',
                  apiKey: fixture.adminKey,
                  body: <String, Object?>{
                    'name': 'Rail Repo',
                    'url': 'https://repo.example.com/index.json',
                  },
                )).readAsString(),
              ) as Map<String, Object?>)['id']!
              as String;
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/repos/$repoId/sync',
        apiKey: fixture.adminKey,
      );
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/install',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'repoId': repoId, 'extensionId': extId},
      );
      await _send(
        fixture.app,
        'POST',
        '/api/v1/extensions/$extId/approve',
        apiKey: fixture.adminKey,
        body: <String, Object?>{'expectedSha256': sha},
      );

      final browseResp = await _send(
        fixture.app,
        'GET',
        '/api/v1/catalog/browse?mediaType=movie&providerId=$extId&rail=$extId:$railId',
        apiKey: fixture.userKey,
      );
      expect(browseResp.statusCode, 200);
      expect(capturedQueries.single['rail'], railId);
      expect(capturedQueries.single['genre'], 'Sci-Fi');
      expect(capturedQueries.single['allowAdult'], 'false');
      expect(capturedQueries.single['isAdult'], 'false');
    });
  });
}
