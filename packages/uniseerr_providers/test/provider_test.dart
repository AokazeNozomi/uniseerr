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
}
