import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

import '../bin/copy_providers.dart' as pack;
import 'test_support.dart';

void main() {
  test(
    'bundled metadata extensions expose only TMDB and AniList JS providers',
    () async {
      final installed = await ProviderExtension.installed();
      expect(installed.map((entry) => entry.id).toSet(), {'tmdb', 'anilist'});

      final manifests = await ProviderExtension.manifests();
      expect(manifests.keys.toSet(), {'tmdb', 'anilist'});
      expect(await ProviderExtension.coverHosts(), {
        'image.tmdb.org',
        's4.anilist.co',
      });

      await expectLater(
        ProviderExtension.load('../missing'),
        throwsA(isA<ValidationError>()),
      );
    },
  );

  test('CatalogExtension binds TMDB credentials outside JavaScript and rejects echoed secrets', () async {
    final client = MockClient((request) async {
      expect(request.url.host, 'api.themoviedb.org');
      expect(request.url.queryParameters['api_key'], 'fixture-tmdb-key');
      if (request.url.path == '/3/search/multi') {
        return http.Response(
          jsonEncode({
            'results': [
              {
                'id': 42,
                'media_type': 'movie',
                'title': 'Fixture Movie',
                'adult': false,
                'poster_path': '/poster.jpg',
              },
            ],
          }),
          200,
        );
      }
      return http.Response('leaked fixture-tmdb-key', 200);
    });
    final tmdb = CatalogExtension(
      'tmdb',
      'api.themoviedb.org',
      client: client,
      querySecret: 'fixture-tmdb-key',
    );
    addTearDown(tmdb.close);

    final items = await tmdb.items('search', {
      'query': 'Fixture',
      'allowAdult': false,
    });
    expect(items.single['externalId'], '42');
    expect(items.single['providerId'], 'tmdb');
    expect(
      items.single['coverRef'],
      'https://image.tmdb.org/t/p/w500/poster.jpg',
    );

    await expectLater(
      tmdb.items('detail', {'mediaType': 'movie', 'id': 42}),
      throwsA(isA<UpstreamError>()),
    );
  });

  test(
    'CatalogExtension runs AniList GraphQL extension over pinned host',
    () async {
      final client = MockClient((request) async {
        expect(request.url.host, 'graphql.anilist.co');
        expect(request.method, 'POST');
        return http.Response(
          jsonEncode({
            'data': {
              'Page': {
                'media': [
                  {
                    'id': 99,
                    'type': 'MANGA',
                    'isAdult': false,
                    'title': {'english': 'Example Manga'},
                    'coverImage': {'large': 'https://s4.anilist.co/cover.jpg'},
                    'genres': ['Action'],
                  },
                ],
              },
            },
          }),
          200,
        );
      });
      final anilist = CatalogExtension(
        'anilist',
        'graphql.anilist.co',
        client: client,
      );
      addTearDown(anilist.close);

      final items = await anilist.items('searchManga', {
        'search': 'Example',
        'page': 1,
        'perPage': 10,
      });
      expect(items.single['externalId'], '99');
      expect(items.single['providerId'], 'anilist');
      expect(items.single['title'], 'Example Manga');
    },
  );

  test(
    'copyProviders packages only matching JS metadata extensions per app',
    () async {
      Future<Set<String>> packageFor(String app) async {
        final output = createPackageTestTempDir('copy_providers_');
        await pack.copyProviders(output, app);
        return output
            .listSync()
            .map((entry) => entry.uri.pathSegments.last)
            .toSet();
      }

      expect(await packageFor('uniseerr'), {'tmdb.js', 'anilist.js'});
      expect(await packageFor('inkarr'), {'anilist.js'});
      expect(await packageFor('phonarr'), isEmpty);
    },
  );

  test(
    'CatalogExtension maps invalid UTF-8 response bodies to UpstreamError',
    () async {
      final client = MockClient((request) async {
        return http.Response.bytes(const <int>[0xFF, 0xFE, 0xFD], 200);
      });
      final tmdb = CatalogExtension(
        'tmdb',
        'api.themoviedb.org',
        client: client,
        querySecret: 'fixture-tmdb-key',
      );
      addTearDown(tmdb.close);

      await expectLater(
        tmdb.items('search', {'query': 'Fixture', 'allowAdult': false}),
        throwsA(isA<UpstreamError>()),
      );
    },
  );

  test(
    'ProviderExtension.installed skips non-matching .js filenames',
    () async {
      final dir = createPackageTestTempDir('provider_stray_');
      File('${dir.path}/STRAY.js').writeAsStringSync('// ignored');
      File('${dir.path}/valid_ext.js').writeAsStringSync(
        'export function manifest() { return { id: "valid_ext" }; }',
      );
      ProviderExtension.setDirectoryOverride(dir);
      addTearDown(() => ProviderExtension.setDirectoryOverride(null));

      final installed = await ProviderExtension.installed();
      expect(installed.map((entry) => entry.id), <String>['valid_ext']);
    },
  );

  test('CatalogExtension rejects traversal/backslash/control paths and empty querySecret', () async {
    final dir = createPackageTestTempDir('catalog_path_');
    for (final entry in <String, String>{
      'traversal': '/3/../admin',
      'backslash': r'/3\admin',
      'control': '/3/search\r\nX-Inject: 1',
    }.entries) {
      File('${dir.path}/ext_${entry.key}.js').writeAsStringSync('''
function* provider() {
  yield { path: ${jsonEncode(entry.value)}, query: {}, credential: 'api_key' };
  return { items: [] };
}
''');
    }
    File('${dir.path}/ext_empty_secret.js').writeAsStringSync('''
function* provider() {
  const response = yield { path: '/3/ok', query: {}, credential: 'api_key' };
  return { items: [{ ok: response.body === 'clean' }] };
}
''');
    ProviderExtension.setDirectoryOverride(dir);
    addTearDown(() => ProviderExtension.setDirectoryOverride(null));

    final mockClient = MockClient((_) async => http.Response('clean', 200));
    for (final key in <String>['traversal', 'backslash', 'control']) {
      final ext = CatalogExtension(
        'ext_$key',
        'api.example.com',
        client: mockClient,
        querySecret: 'fixture-key',
      );
      await expectLater(
        ext.items('search', const <String, Object?>{}),
        throwsA(isA<ForbiddenError>()),
        reason: 'Should reject $key path',
      );
    }

    final emptySecretExt = CatalogExtension(
      'ext_empty_secret',
      'api.example.com',
      client: mockClient,
      querySecret: '',
    );
    final items = await emptySecretExt.items(
      'search',
      const <String, Object?>{},
    );
    expect(items.single['ok'], isTrue);
  });

  test('tmdb.js detail for tv returns seasons metadata', () async {
    final client = MockClient((request) async {
      expect(request.url.host, 'api.themoviedb.org');
      expect(request.url.path, '/3/tv/1396');
      return http.Response(
        jsonEncode({
          'id': 1396,
          'name': 'Example Series',
          'adult': false,
          'first_air_date': '2020-01-01',
          'number_of_episodes': 22,
          'external_ids': {'tvdb_id': 81189, 'imdb_id': 'tt0903747'},
          'seasons': [
            {
              'season_number': 0,
              'name': 'Specials',
              'episode_count': 2,
              'air_date': '2020-02-01',
            },
            {'season_number': 1, 'episode_count': 10, 'air_date': '2020-01-01'},
            {
              'season_number': 2,
              'name': 'Season Two',
              'episode_count': 12,
              'air_date': null,
            },
            {'season_number': 'bad', 'name': 'Ignored'},
          ],
        }),
        200,
      );
    });
    final tmdb = CatalogExtension(
      'tmdb',
      'api.themoviedb.org',
      client: client,
      querySecret: 'fixture-tmdb-key',
    );
    addTearDown(tmdb.close);

    final items = await tmdb.items('detail', {'mediaType': 'tv', 'id': 1396});
    expect(items, hasLength(1));
    expect(items.single['externalIds'], {
      'tmdbId': 1396,
      'tvdbId': 81189,
      'imdbId': 'tt0903747',
    });
    expect(items.single['seasons'], [
      {
        'seasonNumber': 0,
        'name': 'Specials',
        'episodeCount': 2,
        'airDate': '2020-02-01',
      },
      {
        'seasonNumber': 1,
        'name': 'Season 1',
        'episodeCount': 10,
        'airDate': '2020-01-01',
      },
      {'seasonNumber': 2, 'name': 'Season Two', 'episodeCount': 12},
    ]);
  });

  test('CatalogExtension rejects query/fragment/scheme in path, invalid credential, query control chars, and bad content-type', () async {
    final dir = createPackageTestTempDir('catalog_hardening_');
    for (final entry in <String, String>{
      'query_path': '/3/search?admin=1',
      'frag_path': '/3/search#frag',
      'scheme_path': '/3/http://evil.example',
    }.entries) {
      File('${dir.path}/ext_${entry.key}.js').writeAsStringSync('''
function* provider() {
  yield { path: ${jsonEncode(entry.value)}, query: {}, credential: 'api_key' };
  return { items: [] };
}
''');
    }
    File('${dir.path}/ext_bad_cred.js').writeAsStringSync('''
function* provider() {
  yield { path: '/3/ok', query: {}, credential: 123 };
  return { items: [] };
}
''');
    File('${dir.path}/ext_missing_cred.js').writeAsStringSync('''
function* provider() {
  yield { path: '/3/ok', query: {} };
  return { items: [] };
}
''');
    File('${dir.path}/ext_bad_query.js').writeAsStringSync('''
function* provider() {
  yield { path: '/3/ok', query: { a: "bad\\r\\nval" }, credential: 'api_key' };
  return { items: [] };
}
''');
    File('${dir.path}/ext_ok.js').writeAsStringSync('''
function* provider() {
  yield { path: '/3/ok', query: {}, credential: 'api_key' };
  return { items: [] };
}
''');
    ProviderExtension.setDirectoryOverride(dir);
    addTearDown(() => ProviderExtension.setDirectoryOverride(null));

    final mockClient = MockClient(
      (_) async => http.Response(
        '{"ok":true}',
        200,
        headers: const <String, String>{'content-type': 'application/json'},
      ),
    );
    for (final key in <String>[
      'query_path',
      'frag_path',
      'scheme_path',
      'bad_cred',
      'missing_cred',
      'bad_query',
    ]) {
      final ext = CatalogExtension(
        'ext_$key',
        'api.example.com',
        client: mockClient,
        querySecret: 'fixture-key',
      );
      await expectLater(
        ext.items('search', const <String, Object?>{}),
        throwsA(isA<ForbiddenError>()),
        reason: 'Should reject $key',
      );
    }

    final binaryClient = MockClient(
      (_) async => http.Response.bytes(
        const <int>[0x00, 0x01, 0x02],
        200,
        headers: const <String, String>{
          'content-type': 'application/octet-stream',
        },
      ),
    );
    final binaryExt = CatalogExtension(
      'ext_ok',
      'api.example.com',
      client: binaryClient,
      querySecret: 'fixture-key',
    );
    await expectLater(
      binaryExt.items('search', const <String, Object?>{}),
      throwsA(isA<UpstreamError>()),
    );
    final controlContentTypeClient = MockClient(
      (_) async => http.Response(
        '{}',
        200,
        headers: const <String, String>{
          'content-type': 'application/json\r\nX-Test: 1',
        },
      ),
    );
    final controlContentTypeExt = CatalogExtension(
      'ext_ok',
      'api.example.com',
      client: controlContentTypeClient,
      querySecret: 'fixture-key',
    );
    await expectLater(
      controlContentTypeExt.items('search', const <String, Object?>{}),
      throwsA(isA<UpstreamError>()),
    );
  });

  test('CatalogExtension enforces shared request_transport host, method, header, body, size, and status checks', () async {
    final dir = createPackageTestTempDir('catalog_transport_');
    for (final entry in <String, String>{
      'bad_host': "{ host: 'other.example.com', path: '/3/ok', query: {}, credential: 'api_key' }",
      'bad_method': "{ method: 'DELETE', path: '/3/ok', query: {}, credential: 'api_key' }",
      'bad_header': "{ path: '/3/ok', headers: { 'Proxy-Authorization': 'Basic x' }, query: {}, credential: 'api_key' }",
      'get_body': "{ method: 'GET', path: '/3/ok', body: { a: 1 }, query: {}, credential: 'api_key' }",
    }.entries) {
      File('${dir.path}/tx_${entry.key}.js').writeAsStringSync('''
function* provider() {
  yield ${entry.value};
  return { items: [] };
}
''');
    }
    File('${dir.path}/tx_ok.js').writeAsStringSync('''
function* provider() {
  const response = yield { path: '/3/ok', query: {}, credential: 'api_key' };
  return { items: [{ body: response.body }] };
}
''');
    ProviderExtension.setDirectoryOverride(dir);
    addTearDown(() => ProviderExtension.setDirectoryOverride(null));

    final okClient = MockClient(
      (_) async => http.Response(
        '{"ok":true}',
        200,
        headers: const <String, String>{'content-type': 'application/json'},
      ),
    );
    for (final key in <String>[
      'bad_host',
      'bad_method',
      'bad_header',
      'get_body',
    ]) {
      final ext = CatalogExtension(
        'tx_$key',
        'api.example.com',
        client: okClient,
        querySecret: 'fixture-key',
      );
      await expectLater(
        ext.items('search', const <String, Object?>{}),
        throwsA(isA<ForbiddenError>()),
        reason: 'Expected $key to be rejected',
      );
    }

    final oversizedClient = MockClient(
      (_) async => http.Response(
        '{"data":"${'x' * 64}"}',
        200,
        headers: const <String, String>{'content-type': 'application/json'},
      ),
    );
    final oversizedExt = CatalogExtension(
      'tx_ok',
      'api.example.com',
      client: oversizedClient,
      querySecret: 'fixture-key',
      maxResponseBytes: 32,
    );
    await expectLater(
      oversizedExt.items('search', const <String, Object?>{}),
      throwsA(isA<UpstreamError>()),
    );

    for (final entry in <int, Matcher>{
      404: isA<NotFoundError>(),
      429: isA<RateLimitError>(),
      500: isA<UpstreamError>(),
    }.entries) {
      final statusClient = MockClient(
        (_) async => http.Response('err', entry.key),
      );
      final statusExt = CatalogExtension(
        'tx_ok',
        'api.example.com',
        client: statusClient,
        querySecret: 'fixture-key',
      );
      await expectLater(
        statusExt.items('search', const <String, Object?>{}),
        throwsA(entry.value),
        reason: 'Expected HTTP ${entry.key} mapping',
      );
    }
  });

  test('CatalogExtension guards cancelResponseStream against async stream and cancel errors (P3-B2)', () async {
    final dir = createPackageTestTempDir('catalog_cancel_stream_');
    File('${dir.path}/tx_cancel_ok.js').writeAsStringSync('''
function* provider() {
  yield { path: '/3/ok', query: {}, credential: 'api_key' };
  return { items: [] };
}
''');
    ProviderExtension.setDirectoryOverride(dir);
    addTearDown(() => ProviderExtension.setDirectoryOverride(null));

    final uncaughtErrors = <Object>[];
    await runZonedGuarded(() async {
      final non2xxErrorStreamClient = MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream<List<int>>.error(StateError('async reset on 500')),
          500,
        ),
      );
      final non2xxExt = CatalogExtension(
        'tx_cancel_ok',
        'api.example.com',
        client: non2xxErrorStreamClient,
        querySecret: 'fixture-key',
      );
      await expectLater(
        non2xxExt.items('search', const <String, Object?>{}),
        throwsA(isA<UpstreamError>()),
      );
      await pumpEventQueue();

      final failingCancelController = StreamController<List<int>>(
        onCancel: () => Future<void>.error(StateError('cancel boom')),
      );
      addTearDown(() async {
        if (!failingCancelController.isClosed) {
          await failingCancelController.close();
        }
      });
      final badContentTypeClient = MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream<List<int>>.error(StateError('async reset on bad type')),
          200,
          headers: const <String, String>{
            'content-type': 'application/octet-stream',
          },
        ),
      );
      final badContentTypeExt = CatalogExtension(
        'tx_cancel_ok',
        'api.example.com',
        client: badContentTypeClient,
        querySecret: 'fixture-key',
      );
      await expectLater(
        badContentTypeExt.items('search', const <String, Object?>{}),
        throwsA(isA<UpstreamError>()),
      );
      await pumpEventQueue();

      final failingCancelClient = MockClient.streaming(
        (_, _) async =>
            http.StreamedResponse(failingCancelController.stream, 502),
      );
      final failingCancelExt = CatalogExtension(
        'tx_cancel_ok',
        'api.example.com',
        client: failingCancelClient,
        querySecret: 'fixture-key',
      );
      await expectLater(
        failingCancelExt.items('search', const <String, Object?>{}),
        throwsA(isA<UpstreamError>()),
      );
      await pumpEventQueue();
    }, (error, _) => uncaughtErrors.add(error));

    expect(uncaughtErrors, isEmpty);
  });
}
