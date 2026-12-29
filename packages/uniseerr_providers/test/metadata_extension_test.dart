import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

MetadataExtensionManifest _manifest({
  String id = 'sample',
  List<String> hosts = const <String>['api.example.com'],
  List<String> covers = const <String>['cdn.example.com'],
  String contentRating = 'mixed',
  List<MetadataSettingField> settings = const <MetadataSettingField>[],
}) {
  return MetadataExtensionManifest.fromJson(<String, Object?>{
    'id': id,
    'name': 'Sample Extension',
    'version': '1.0.0',
    'description': 'Fixture metadata extension.',
    'apps': const <String>['uniseerr'],
    'hosts': hosts,
    'covers': covers,
    'media': const <String>['movie'],
    'contentRating': contentRating,
    'languages': const <String>['en'],
    'rails': const <Map<String, Object?>>[
      <String, Object?>{
        'id': 'featured',
        'label': 'Featured',
        'mediaType': 'movie',
      },
    ],
    'settings': settings.map((field) => field.toJson()).toList(),
  });
}

void main() {
  group('MetadataExtensionManifest validation', () {
    test('round-trips valid manifest JSON', () {
      final raw = <String, Object?>{
        'id': 'fixture_meta',
        'name': 'Fixture Meta',
        'version': '2.1.0',
        'description': 'Valid manifest',
        'apps': <String>['uniseerr', 'inkarr'],
        'hosts': <String>['api.example.com', 'pages.example.org'],
        'covers': <String>['images.example.com'],
        'media': <String>['movie', 'manga'],
        'contentRating': 'mixed',
        'languages': <String>['en', 'ja'],
        'rails': <Map<String, Object?>>[
          <String, Object?>{
            'id': 'popular',
            'label': 'Popular',
            'description': 'Most popular titles',
            'mediaType': 'movie',
            'sort': 'popularity.desc',
            'adultOnly': false,
            'params': <String, Object?>{'page': 1},
          },
        ],
        'settings': <Map<String, Object?>>[
          <String, Object?>{
            'key': 'apiKey',
            'label': 'API Key',
            'type': 'secret',
            'secret': true,
            'required': false,
            'description': 'Credential injected by Dart only',
            'inject': <String, Object?>{
              'kind': 'header',
              'name': 'Authorization',
              'hosts': <String>['api.example.com'],
            },
          },
        ],
      };

      final parsed = MetadataExtensionManifest.fromJson(raw);
      expect(parsed.id, 'fixture_meta');
      expect(parsed.hosts, <String>['api.example.com', 'pages.example.org']);
      expect(parsed.covers, <String>['images.example.com']);
      expect(parsed.contentRating, 'mixed');
      expect(parsed.settings.single.secret, isTrue);
      expect(parsed.settings.single.inject?.kind, 'header');
      expect(parsed.settings.single.inject?.hosts, <String>['api.example.com']);

      final reparsed = MetadataExtensionManifest.fromJson(parsed.toJson());
      expect(reparsed.toJson(), parsed.toJson());
    });

    test('rejects invalid hosts and covers', () {
      const invalidHosts = <String>[
        'https://api.example.com',
        'http://api.example.com',
        'api.example.com/path',
        'api.example.com?query=1',
        'api.example.com#fragment',
        'api.example.com:443',
        'api.example.com.',
        '*.example.com',
        '*',
        'API.EXAMPLE.COM',
        ' api.example.com',
        'api.example.com ',
        '1.1.1.1',
        '127.0.0.1',
        '10.0.0.1',
        '172.16.0.1',
        '192.168.1.1',
        '100.64.0.1',
        '169.254.169.254',
        '::1',
        '[::1]',
        '2606:4700:4700::1111',
        'fc00::1',
        'fe80::1',
        'localhost',
        'api.localhost',
        'service.local',
        'service.internal',
        'router.home.arpa',
        'printer.lan',
        'host.localdomain',
        'intranet',
        'api..example.com',
        'api.example.com\r\nX-Test: 1',
      ];

      for (final invalid in invalidHosts) {
        expect(
          () => _manifest(hosts: <String>[invalid]),
          throwsA(isA<ValidationError>()),
          reason: 'Expected host "$invalid" to be rejected',
        );
        expect(
          () => _manifest(covers: <String>[invalid]),
          throwsA(isA<ValidationError>()),
          reason: 'Expected cover "$invalid" to be rejected',
        );
      }
    });

    test(
      'rejects invalid contentRating and inject.hosts outside manifest.hosts',
      () {
        expect(
          () => _manifest(contentRating: 'explicit'),
          throwsA(isA<ValidationError>()),
        );

        expect(
          () => _manifest(
            hosts: const <String>['api.example.com'],
            settings: const <MetadataSettingField>[
              MetadataSettingField(
                key: 'apiKey',
                label: 'API Key',
                type: 'secret',
                secret: true,
                inject: MetadataCredentialInjection(
                  kind: 'query',
                  name: 'api_key',
                  hosts: <String>['other.example.com'],
                ),
              ),
            ],
          ),
          throwsA(isA<ValidationError>()),
        );

        expect(
          () => _manifest(
            hosts: const <String>['api.example.com'],
            settings: const <MetadataSettingField>[
              MetadataSettingField(
                key: 'apiKey',
                label: 'API Key',
                type: 'secret',
                secret: true,
                inject: MetadataCredentialInjection(
                  kind: 'query',
                  name: 'api_key',
                  hosts: <String>[],
                ),
              ),
            ],
          ),
          throwsA(isA<ValidationError>()),
        );

        expect(
          () => MetadataCredentialInjection.fromJson(const <String, Object?>{
            'kind': 'body',
            'name': 'token',
          }),
          throwsA(isA<ValidationError>()),
        );
      },
    );
  });

  group('MetadataExtensionHost', () {
    late ProviderPool pool;

    setUp(() {
      pool = ProviderPool(workers: 1, idle: const Duration(minutes: 5));
    });

    tearDown(() {
      pool.close();
    });

    test('supports GET/POST JSON and HTML/text returning status, body, and contentType', () async {
      final client = MockClient((request) async {
        if (request.url.host == 'api.example.com' && request.method == 'POST') {
          expect(request.url.path, '/v1/query');
          expect(jsonDecode(request.body), <String, Object?>{'term': 'test'});
          return http.Response(
            jsonEncode(<String, Object?>{'ok': true}),
            200,
            headers: <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );
        }
        if (request.url.host == 'pages.example.org' &&
            request.method == 'GET') {
          if (request.url.path == '/missing') {
            return http.Response(
              '<html><body>missing</body></html>',
              404,
              headers: <String, String>{
                'content-type': 'text/html; charset=utf-8',
              },
            );
          }
          return http.Response(
            '<html><title>Page</title></html>',
            200,
            headers: <String, String>{
              'content-type': 'text/html; charset=utf-8',
            },
          );
        }
        return http.Response('unexpected', 500);
      });

      final host = MetadataExtensionHost(
        id: 'multi',
        script: '''
function* provider() {
  const jsonRes = yield {
    host: 'api.example.com',
    method: 'POST',
    path: '/v1/query',
    body: { term: 'test' },
  };
  const htmlRes = yield {
    host: 'pages.example.org',
    method: 'GET',
    path: '/item/1',
  };
  const missRes = yield {
    host: 'pages.example.org',
    method: 'GET',
    path: '/missing',
  };
  return { jsonRes, htmlRes, missRes };
}
''',
        manifest: _manifest(
          id: 'multi',
          hosts: const <String>['api.example.com', 'pages.example.org'],
        ),
        pool: pool,
        client: client,
      );
      addTearDown(host.close);

      final result = await host.invoke('browse');
      expect(result['jsonRes'], <String, Object?>{
        'status': 200,
        'body': '{"ok":true}',
        'contentType': 'application/json',
      });
      expect(result['htmlRes'], <String, Object?>{
        'status': 200,
        'body': '<html><title>Page</title></html>',
        'contentType': 'text/html',
      });
      expect(result['missRes'], <String, Object?>{
        'status': 404,
        'body': '<html><body>missing</body></html>',
        'contentType': 'text/html',
      });
    });

    test('rejects disallowed hosts, missing host when ambiguous, invalid methods, and unsafe paths', () async {
      final client = MockClient((_) async => http.Response('{}', 200));
      final manifest = _manifest(
        id: 'guard',
        hosts: const <String>['api.example.com', 'pages.example.org'],
      );

      final cases = <String, String>{
        'disallowed host': "yield { host: 'evil.example.net', path: '/ok' };",
        'missing multi host': "yield { path: '/ok' };",
        'PUT method':
            "yield { host: 'api.example.com', method: 'PUT', path: '/ok' };",
        'DELETE method':
            "yield { host: 'api.example.com', method: 'DELETE', path: '/ok' };",
        'no leading slash':
            "yield { host: 'api.example.com', path: 'relative/path' };",
        'protocol relative':
            "yield { host: 'api.example.com', path: '//evil.example.net/x' };",
        'embedded scheme': "yield { host: 'api.example.com', path: '/https://evil.example.net' };",
        'CRLF': "yield { host: 'api.example.com', path: '/ok\\r\\nX-Bad: 1' };",
        'query in path': "yield { host: 'api.example.com', path: '/ok?a=1' };",
        'fragment in path':
            "yield { host: 'api.example.com', path: '/ok#frag' };",
        'traversal': "yield { host: 'api.example.com', path: '/a/../secret' };",
      };

      for (final entry in cases.entries) {
        final host = MetadataExtensionHost(
          id: 'guard',
          script: 'function* provider() { ${entry.value} return {}; }',
          manifest: manifest,
          pool: pool,
          client: client,
        );
        await expectLater(
          host.invoke('test'),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected ${entry.key} to be rejected',
        );
      }
    });

    test('injects query/header/cookie secrets only on scoped hosts and never exposes them to JS input', () async {
      final observed = <String, Map<String, String>>{};
      final client = MockClient((request) async {
        observed[request.url.host] = <String, String>{
          'query': request.url.queryParameters['api_key'] ?? '',
          'auth': request.headers['authorization'] ?? '',
          'cookie': request.headers['cookie'] ?? '',
        };
        return http.Response(
          jsonEncode(<String, Object?>{'ok': true}),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });

      final redactor = SecretRedactor();
      const querySecret = 'fixture-query-secret-123';
      const headerSecret = 'Bearer fixture-header-secret-456';
      const cookieSecret = 'fixture-cookie-secret-789';

      final manifest = _manifest(
        id: 'secrets',
        hosts: const <String>['api.example.com', 'public.example.org'],
        settings: const <MetadataSettingField>[
          MetadataSettingField(
            key: 'apiKey',
            label: 'API Key',
            type: 'secret',
            secret: true,
            inject: MetadataCredentialInjection(
              kind: 'query',
              name: 'api_key',
              hosts: <String>['api.example.com'],
            ),
          ),
          MetadataSettingField(
            key: 'authHeader',
            label: 'Auth Header',
            type: 'secret',
            secret: true,
            inject: MetadataCredentialInjection(
              kind: 'header',
              name: 'Authorization',
            ),
          ),
          MetadataSettingField(
            key: 'sessionCookie',
            label: 'Session Cookie',
            type: 'secret',
            secret: true,
            inject: MetadataCredentialInjection(
              kind: 'cookie',
              name: 'sid',
              hosts: <String>['api.example.com'],
            ),
          ),
          MetadataSettingField(
            key: 'language',
            label: 'Language',
            type: 'text',
          ),
        ],
      );

      final host = MetadataExtensionHost(
        id: 'secrets',
        script: '''
function* provider(operation, input) {
  yield { host: 'api.example.com', path: '/private', headers: { cookie: 'lang=en; sid=spoof' } };
  yield { host: 'public.example.org', path: '/public', headers: { cookie: 'lang=en' } };
  return {
    hasTopLevelApiKey: 'apiKey' in input,
    hasSettingsApiKey: Boolean(input.settings && 'apiKey' in input.settings),
    hasSettingsAuthHeader: Boolean(input.settings && 'authHeader' in input.settings),
    hasSettingsCookie: Boolean(input.settings && 'sessionCookie' in input.settings),
    language: input.settings?.language ?? null,
  };
}
''',
        manifest: manifest,
        pool: pool,
        client: client,
        redactor: redactor,
        settings: const <String, Object?>{
          'apiKey': querySecret,
          'authHeader': headerSecret,
          'sessionCookie': cookieSecret,
          'language': 'ja',
        },
      );
      addTearDown(host.close);

      final result = await host.invoke('test', const <String, Object?>{
        'apiKey': 'caller-supplied-secret',
        'settings': <String, Object?>{'apiKey': 'nested-secret'},
      });

      expect(result, <String, Object?>{
        'hasTopLevelApiKey': false,
        'hasSettingsApiKey': false,
        'hasSettingsAuthHeader': false,
        'hasSettingsCookie': false,
        'language': 'ja',
      });

      expect(observed['api.example.com'], <String, String>{
        'query': querySecret,
        'auth': headerSecret,
        'cookie': 'lang=en; sid=$cookieSecret',
      });
      // Unscoped authHeader applies to all manifest.hosts; scoped apiKey and
      // sessionCookie must NOT be sent to public.example.org.
      expect(observed['public.example.org'], <String, String>{
        'query': '',
        'auth': headerSecret,
        'cookie': 'lang=en',
      });

      expect(
        redactor.redactString('leak $querySecret $headerSecret $cookieSecret'),
        'leak [REDACTED] [REDACTED] [REDACTED]',
      );
    });

    test('rejects echoed secrets and oversized responses', () async {
      const secret = 'echoed-fixture-secret-value';
      final echoedClient = MockClient(
        (_) async => http.Response(
          'error: bad key $secret',
          401,
          headers: <String, String>{'content-type': 'text/plain'},
        ),
      );
      final host = MetadataExtensionHost(
        id: 'echo',
        script: 'function* provider() { yield { path: "/check" }; return {}; }',
        manifest: _manifest(
          id: 'echo',
          settings: const <MetadataSettingField>[
            MetadataSettingField(
              key: 'apiKey',
              label: 'API Key',
              type: 'secret',
              secret: true,
              inject: MetadataCredentialInjection(
                kind: 'query',
                name: 'api_key',
              ),
            ),
          ],
        ),
        pool: pool,
        client: echoedClient,
        settings: const <String, Object?>{'apiKey': secret},
      );

      await expectLater(host.invoke('test'), throwsA(isA<UpstreamError>()));

      final oversizedClient = MockClient(
        (_) async => http.Response(
          'x' * 128,
          200,
          headers: <String, String>{'content-type': 'text/plain'},
        ),
      );
      final smallHost = MetadataExtensionHost(
        id: 'big',
        script: 'function* provider() { yield { path: "/check" }; return {}; }',
        manifest: _manifest(id: 'big'),
        pool: pool,
        client: oversizedClient,
        maxResponseBytes: 64,
      );
      await expectLater(
        smallHost.invoke('test'),
        throwsA(isA<UpstreamError>()),
      );
    });
  });

  group('Built-in TMDB and AniList manifests and browse', () {
    test(
      'tmdb.js exposes valid MetadataExtensionManifest and handles browse',
      () async {
        final extension = await ProviderExtension.load('tmdb');
        final rawManifest = await extension.describe();
        final manifest = MetadataExtensionManifest.fromJson(rawManifest);

        expect(manifest.id, 'tmdb');
        expect(manifest.hosts, <String>['api.themoviedb.org']);
        expect(manifest.covers, <String>['image.tmdb.org']);
        expect(manifest.media, <String>['movie', 'tv']);
        expect(manifest.contentRating, 'mixed');
        expect(manifest.languages, isNotEmpty);
        expect(manifest.rails, isNotEmpty);
        expect(manifest.settings.single.key, 'apiKey');
        expect(manifest.settings.single.secret, isTrue);
        expect(manifest.settings.single.inject?.kind, 'query');
        expect(manifest.settings.single.inject?.name, 'api_key');

        final pool = ProviderPool(workers: 1);
        addTearDown(pool.close);
        final client = MockClient((request) async {
          expect(request.url.host, 'api.themoviedb.org');
          expect(request.url.path, '/3/trending/movie/week');
          expect(request.url.queryParameters['api_key'], 'tmdb-fixture-key');
          return http.Response(
            jsonEncode(<String, Object?>{
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 7,
                  'media_type': 'movie',
                  'title': 'Trending Fixture',
                  'adult': false,
                  'poster_path': '/trend.jpg',
                },
              ],
            }),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        });

        final host = MetadataExtensionHost(
          id: 'tmdb',
          script: await _readProviderScript('tmdb'),
          manifest: manifest,
          pool: pool,
          client: client,
          settings: const <String, Object?>{'apiKey': 'tmdb-fixture-key'},
        );
        addTearDown(host.close);

        final result = await host.invoke('browse', const <String, Object?>{
          'rail': 'trending_movies',
          'allowAdult': false,
        });
        final items = (result['items']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(items.single['externalId'], '7');
        expect(items.single['title'], 'Trending Fixture');
      },
    );

    test(
      'anilist.js exposes valid MetadataExtensionManifest and handles browse',
      () async {
        final extension = await ProviderExtension.load('anilist');
        final rawManifest = await extension.describe();
        final manifest = MetadataExtensionManifest.fromJson(rawManifest);

        expect(manifest.id, 'anilist');
        expect(manifest.hosts, <String>['graphql.anilist.co']);
        expect(manifest.covers, <String>['s4.anilist.co']);
        expect(manifest.media, <String>['manga', 'anime']);
        expect(manifest.contentRating, 'mixed');
        expect(manifest.languages, isNotEmpty);
        expect(manifest.rails, isNotEmpty);

        final pool = ProviderPool(workers: 1);
        addTearDown(pool.close);
        final client = MockClient((request) async {
          expect(request.url.host, 'graphql.anilist.co');
          expect(request.method, 'POST');
          final payload = jsonDecode(request.body) as Map<String, Object?>;
          final variables = payload['variables']! as Map<String, Object?>;
          expect(variables['type'], 'ANIME');
          expect(variables['sort'], <String>['TRENDING_DESC']);
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Page': <String, Object?>{
                  'media': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 101,
                      'type': 'ANIME',
                      'isAdult': false,
                      'title': <String, Object?>{'english': 'Example Anime'},
                      'coverImage': <String, Object?>{
                        'large': 'https://s4.anilist.co/anime.jpg',
                      },
                      'genres': <String>['Sci-Fi'],
                    },
                  ],
                },
              },
            }),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        });

        final host = MetadataExtensionHost(
          id: 'anilist',
          script: await _readProviderScript('anilist'),
          manifest: manifest,
          pool: pool,
          client: client,
        );
        addTearDown(host.close);

        final result = await host.invoke('browse', const <String, Object?>{
          'rail': 'trending_anime',
          'allowAdult': false,
        });
        final items = (result['items']! as List<Object?>)
            .cast<Map<String, Object?>>();
        expect(items.single['externalId'], '101');
        expect(items.single['mediaType'], 'anime');
        expect(items.single['title'], 'Example Anime');
      },
    );

    test('rejects RFC 3986 %20-encoded echoed secrets containing spaces and honors query alongside rail in tmdb.js', () async {
      final pool = ProviderPool(workers: 1);
      addTearDown(pool.close);
      const secret = 'Bearer secret token value';
      final echoedHost = MetadataExtensionHost(
        id: 'echo_space',
        script: 'function* provider() { yield { path: "/check" }; return {}; }',
        manifest: _manifest(
          id: 'echo_space',
          settings: const <MetadataSettingField>[
            MetadataSettingField(
              key: 'authorization',
              label: 'Authorization',
              type: 'secret',
              secret: true,
              inject: MetadataCredentialInjection(
                kind: 'header',
                name: 'authorization',
              ),
            ),
          ],
        ),
        pool: pool,
        client: MockClient(
          (_) async => http.Response(
            'leaked=${Uri.encodeComponent(secret)}',
            200,
            headers: <String, String>{'content-type': 'text/plain'},
          ),
        ),
        settings: const <String, Object?>{'authorization': secret},
      );
      addTearDown(echoedHost.close);
      await expectLater(
        echoedHost.invoke('test'),
        throwsA(isA<UpstreamError>()),
      );

      final tmdbManifest = MetadataExtensionManifest.fromJson(
        await (await ProviderExtension.load('tmdb')).describe(),
      );
      String? requestedPath;
      String? requestedQuery;
      final tmdbHost = MetadataExtensionHost(
        id: 'tmdb',
        script: await _readProviderScript('tmdb'),
        manifest: tmdbManifest,
        pool: pool,
        client: MockClient((request) async {
          requestedPath = request.url.path;
          requestedQuery = request.url.queryParameters['query'];
          return http.Response(
            jsonEncode(<String, Object?>{
              'results': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 42,
                  'media_type': 'movie',
                  'title': 'Dune',
                  'adult': false,
                },
              ],
            }),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }),
        settings: const <String, Object?>{'apiKey': 'tmdb-fixture-key'},
      );
      addTearDown(tmdbHost.close);

      final browseResult = await tmdbHost.invoke(
        'browse',
        const <String, Object?>{
          'rail': 'trending_movies',
          'query': 'dune',
          'mediaType': 'movie',
          'allowAdult': false,
        },
      );
      expect(requestedPath, '/3/search/multi');
      expect(requestedQuery, 'dune');
      final items = (browseResult['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(items.single['title'], 'Dune');

      const spacedQuerySecret = 'legacy key with spaces';
      for (final encoded in <String>[
        Uri.encodeComponent(spacedQuerySecret),
        Uri.encodeQueryComponent(spacedQuerySecret),
      ]) {
        final legacyExtension = CatalogExtension(
          'tmdb',
          'api.themoviedb.org',
          querySecret: spacedQuerySecret,
          client: MockClient(
            (_) async => http.Response(
              '{"error":"leaked $encoded"}',
              200,
              headers: <String, String>{'content-type': 'application/json'},
            ),
          ),
        );
        addTearDown(legacyExtension.close);
        await expectLater(
          legacyExtension.items('discover', const <String, Object?>{
            'mediaType': 'movie',
            'allowAdult': false,
          }),
          throwsA(isA<UpstreamError>()),
        );
      }

      // anilist.js must map input.query -> GraphQL variables.search on operation === 'search'.
      final anilistManifest = MetadataExtensionManifest.fromJson(
        await (await ProviderExtension.load('anilist')).describe(),
      );
      Map<String, Object?>? capturedVariables;
      final anilistHost = MetadataExtensionHost(
        id: 'anilist',
        script: await _readProviderScript('anilist'),
        manifest: anilistManifest,
        pool: pool,
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          capturedVariables = (body['variables']! as Map<String, Object?>);
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Page': <String, Object?>{
                  'media': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 501,
                      'type': 'ANIME',
                      'title': <String, Object?>{'romaji': 'Frieren'},
                      'isAdult': false,
                    },
                  ],
                },
              },
            }),
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(anilistHost.close);
      final anilistSearch = await anilistHost.invoke(
        'search',
        const <String, Object?>{
          'query': 'frieren',
          'mediaType': 'anime',
          'allowAdult': false,
        },
      );
      expect(capturedVariables?['search'], 'frieren');
      expect(capturedVariables?['type'], 'ANIME');
      expect(capturedVariables?['isAdult'], isFalse);
      final searchItems = (anilistSearch['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(searchItems.single['title'], 'Frieren');

      // Verify searchManga propagates allowAdult=false -> isAdult=false,
      // search uppercases lowercase type, and detail maps mediaType -> type.
      String? capturedQuery;
      final anilistExtraHost = MetadataExtensionHost(
        id: 'anilist',
        script: await _readProviderScript('anilist'),
        manifest: anilistManifest,
        pool: pool,
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          capturedQuery = body['query'] as String?;
          capturedVariables = body['variables']! as Map<String, Object?>;
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Page': <String, Object?>{
                  'media': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 601,
                      'title': <String, Object?>{'romaji': 'Yotsuba'},
                      'isAdult': false,
                    },
                  ],
                },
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
        }),
      );
      addTearDown(anilistExtraHost.close);

      await anilistExtraHost.invoke('searchManga', const <String, Object?>{
        'query': 'yotsuba',
        'page': 1,
        'perPage': 5,
        'allowAdult': false,
      });
      expect(capturedQuery, contains(r'$isAdult: Boolean'));
      expect(capturedQuery, contains(r'isAdult: $isAdult'));
      expect(capturedVariables?['search'], 'yotsuba');
      expect(capturedVariables?['isAdult'], isFalse);

      await anilistExtraHost.invoke('search', const <String, Object?>{
        'query': 'monster',
        'type': 'manga',
        'limit': 7,
      });
      expect(capturedVariables?['type'], 'MANGA');
      expect(capturedVariables?['perPage'], 7);

      final detailResult = await anilistExtraHost.invoke(
        'detail',
        const <String, Object?>{'id': '602', 'mediaType': 'anime'},
      );
      expect(capturedVariables?['id'], 602);
      expect(capturedVariables?['id'], isA<int>());
      expect(capturedVariables?['type'], 'ANIME');
      final detailItems = (detailResult['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(detailItems.single['mediaType'], 'anime');

      final invalidDetail = await anilistExtraHost.invoke(
        'detail',
        const <String, Object?>{'id': 'invalid', 'mediaType': 'anime'},
      );
      expect(invalidDetail['items'], isEmpty);

      await anilistExtraHost.invoke('mangaById', const <String, Object?>{
        'id': '601',
      });
      expect(capturedVariables?['id'], 601);
      expect(capturedVariables?['id'], isA<int>());

      // Direct discover normalizes mediaType, allowAdult=false, and limit.
      await anilistExtraHost.invoke('discover', const <String, Object?>{
        'mediaType': 'anime',
        'allowAdult': false,
        'limit': 10,
      });
      expect(capturedVariables?['type'], 'ANIME');
      expect(capturedVariables?['isAdult'], isFalse);
      expect(capturedVariables?['perPage'], 10);

      // Stray type on searchManga must not override manga mediaType.
      final mangaResult = await anilistExtraHost.invoke(
        'searchManga',
        const <String, Object?>{
          'query': 'yotsuba',
          'type': 'ANIME',
          'page': 1,
          'perPage': 5,
        },
      );
      final mangaItems = (mangaResult['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(mangaItems.single['mediaType'], 'manga');
    });

    test('encodes unencoded bracketed FSR path segments once without double encoding', () async {
      final pool = ProviderPool(workers: 1);
      addTearDown(pool.close);
      Uri? capturedUri;
      final host = MetadataExtensionHost(
        id: 'fsr_smoke',
        script: '''
function* provider() {
  const res = yield {
    host: 'api.example.com',
    method: 'GET',
    path: '/home/fsr/ajax/=/language/jp/work_type[0]/MNG/order[0]/trend/page/1',
  };
  return res;
}
''',
        manifest: _manifest(
          id: 'fsr_smoke',
          hosts: const <String>['api.example.com'],
        ),
        pool: pool,
        client: MockClient((request) async {
          capturedUri = request.url;
          return http.Response(
            '{"ok":true}',
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(host.close);

      final result = await host.invoke('browse');
      expect(result['status'], 200);
      expect(capturedUri, isNotNull);
      expect(capturedUri!.scheme, 'https');
      expect(capturedUri!.host, 'api.example.com');
      expect(
        capturedUri!.path,
        '/home/fsr/ajax/=/language/jp/work_type%5B0%5D/MNG/order%5B0%5D/trend/page/1',
      );
      expect(capturedUri!.toString(), isNot(contains('%255B')));
      expect(capturedUri!.toString(), isNot(contains('%255D')));
    });
  });
}

Future<String> _readProviderScript(String id) async {
  final dir = await ProviderExtension.directory();
  return File.fromUri(dir.uri.resolve('$id.js')).readAsString();
}
