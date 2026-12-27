import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../bin/copy_providers.dart' as pack;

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
        final output = await Directory.systemTemp.createTemp('copy_providers_');
        addTearDown(() => output.delete(recursive: true));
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
}
