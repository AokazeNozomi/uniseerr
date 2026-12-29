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
        throwsA(
          isA<UpstreamError>().having(
            (error) => error.code,
            'code',
            'response_size_exceeded',
          ),
        ),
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

  group('jpProxyPolicy and proxy routing', () {
    late ProviderPool pool;

    setUp(() {
      pool = ProviderPool(workers: 1, idle: const Duration(minutes: 5));
    });

    tearDown(() {
      pool.close();
    });

    test('validates jpProxyPolicy and round-trips through JSON', () {
      final defaultManifest = _manifest();
      expect(defaultManifest.jpProxyPolicy, 'never');
      expect(defaultManifest.toJson()['jpProxyPolicy'], 'never');

      for (final policy in const <String>['never', 'preferred', 'always']) {
        final json = _manifest().toJson()..['jpProxyPolicy'] = policy;
        final parsed = MetadataExtensionManifest.fromJson(json);
        expect(parsed.jpProxyPolicy, policy);
        expect(
          MetadataExtensionManifest.fromJson(parsed.toJson()).jpProxyPolicy,
          policy,
        );
      }

      for (final invalid in const <Object>['sometimes', '', true, 42]) {
        final json = _manifest().toJson()..['jpProxyPolicy'] = invalid;
        expect(
          () => MetadataExtensionManifest.fromJson(json),
          throwsA(isA<ValidationError>()),
          reason: 'Expected jpProxyPolicy "$invalid" to be rejected',
        );
      }
    });

    test(
      'resolves usesProxy across never, preferred, always, and override',
      () async {
        final directCalls = <Uri>[];
        final proxyCalls = <Uri>[];
        final directClient = MockClient((request) async {
          directCalls.add(request.url);
          return http.Response(
            '{"via":"direct"}',
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        });
        final proxyClient = MockClient((request) async {
          proxyCalls.add(request.url);
          return http.Response(
            '{"via":"proxy"}',
            200,
            headers: <String, String>{'content-type': 'application/json'},
          );
        });

        const script = '''
function* provider() {
  return yield { host: 'api.example.com', path: '/ping' };
}
''';

        MetadataExtensionManifest manifestWithPolicy(String policy) =>
            MetadataExtensionManifest.fromJson(
              _manifest(id: 'proxy_$policy').toJson()
                ..['jpProxyPolicy'] = policy,
            );

        // never ignores jpProxyUri.
        final neverHost = MetadataExtensionHost(
          id: 'proxy_never',
          script: script,
          manifest: manifestWithPolicy('never'),
          pool: pool,
          client: directClient,
          proxyClient: proxyClient,
          jpProxyUri: Uri.parse(
            'http://user:supersecretpass@proxy.internal:8888',
          ),
        );
        addTearDown(neverHost.close);
        expect(neverHost.usesProxy, isFalse);
        expect(
          jsonDecode((await neverHost.invoke('browse'))['body']! as String),
          <String, Object?>{'via': 'direct'},
        );

        // preferred without proxy falls back to direct.
        final preferredDirect = MetadataExtensionHost(
          id: 'proxy_preferred',
          script: script,
          manifest: manifestWithPolicy('preferred'),
          pool: pool,
          client: directClient,
        );
        addTearDown(preferredDirect.close);
        expect(preferredDirect.usesProxy, isFalse);
        await preferredDirect.invoke('browse');

        // preferred with proxyUri + proxyClient routes via proxy.
        final redactor = SecretRedactor();
        final preferredProxy = MetadataExtensionHost(
          id: 'proxy_preferred',
          script: script,
          manifest: manifestWithPolicy('preferred'),
          pool: pool,
          client: directClient,
          proxyClient: proxyClient,
          jpProxyUri: Uri.parse(
            'http://user:proxy-secret-token@proxy.internal:8888',
          ),
          redactor: redactor,
        );
        addTearDown(preferredProxy.close);
        expect(preferredProxy.usesProxy, isTrue);
        expect(
          redactor.redactString('failed via proxy-secret-token'),
          'failed via [REDACTED]',
        );
        expect(
          jsonDecode(
            (await preferredProxy.invoke('browse'))['body']! as String,
          ),
          <String, Object?>{'via': 'proxy'},
        );

        // always without proxy throws ServiceUnavailableError.
        expect(
          () => MetadataExtensionHost(
            id: 'proxy_always',
            script: script,
            manifest: manifestWithPolicy('always'),
            pool: pool,
            client: directClient,
          ),
          throwsA(isA<ServiceUnavailableError>()),
        );

        // always with proxyClient uses proxy.
        final alwaysProxy = MetadataExtensionHost(
          id: 'proxy_always',
          script: script,
          manifest: manifestWithPolicy('always'),
          pool: pool,
          client: directClient,
          proxyClient: proxyClient,
        );
        addTearDown(alwaysProxy.close);
        expect(alwaysProxy.usesProxy, isTrue);
        await alwaysProxy.invoke('browse');

        // useProxyOverride: true on never without proxy throws ServiceUnavailableError.
        expect(
          () => MetadataExtensionHost(
            id: 'proxy_never',
            script: script,
            manifest: manifestWithPolicy('never'),
            pool: pool,
            client: directClient,
            useProxyOverride: true,
          ),
          throwsA(isA<ServiceUnavailableError>()),
        );

        // useProxyOverride: false on always without proxy uses direct cleanly.
        final alwaysForcedDirect = MetadataExtensionHost(
          id: 'proxy_always',
          script: script,
          manifest: manifestWithPolicy('always'),
          pool: pool,
          client: directClient,
          useProxyOverride: false,
        );
        addTearDown(alwaysForcedDirect.close);
        expect(alwaysForcedDirect.usesProxy, isFalse);
        await alwaysForcedDirect.invoke('browse');

        expect(directCalls.length, 3);
        expect(proxyCalls.length, 2);
      },
    );

    test(
      'returns sanitized location on 302 redirect without following',
      () async {
        final client = MockClient((_) async {
          return http.Response(
            'redirecting',
            302,
            headers: <String, String>{
              'content-type': 'text/plain',
              'location':
                  '/home/restricted-access-notice?token=secret-query-value',
            },
          );
        });
        final host = MetadataExtensionHost(
          id: 'redir',
          script: '''
function* provider() {
  return yield { host: 'api.example.com', path: '/restricted' };
}
''',
          manifest: _manifest(id: 'redir'),
          pool: pool,
          client: client,
        );
        addTearDown(host.close);

        final result = await host.invoke('browse');
        expect(result['status'], 302);
        expect(
          result['location'],
          'https://api.example.com/home/restricted-access-notice',
        );
      },
    );
  });

  group('cookie_header injection', () {
    late ProviderPool pool;

    setUp(() {
      pool = ProviderPool(workers: 1, idle: const Duration(minutes: 5));
    });

    tearDown(() {
      pool.close();
    });

    test(
      'validates cookie_header injection target and parses pairs strictly',
      () {
        final validLower = MetadataCredentialInjection.fromJson(
          const <String, Object?>{'kind': 'cookie_header', 'name': 'cookie'},
        );
        expect(validLower.kind, 'cookie_header');
        expect(validLower.name, 'cookie');

        final validTitle = MetadataCredentialInjection.fromJson(
          const <String, Object?>{'kind': 'cookie_header', 'name': 'Cookie'},
        );
        expect(validTitle.kind, 'cookie_header');

        for (final badName in const <String>[
          'set-cookie',
          'authorization',
          'x-cookie',
        ]) {
          expect(
            () => MetadataCredentialInjection.fromJson(<String, Object?>{
              'kind': 'cookie_header',
              'name': badName,
            }),
            throwsA(isA<ValidationError>()),
          );
        }

        expect(
          parseCookieHeaderPairs('locale=ja-jp; session=abc==; flag='),
          <String, String>{'locale': 'ja-jp', 'session': 'abc==', 'flag': ''},
        );

        for (final badHeader in const <String>[
          '',
          '   ',
          ';;;',
          'noequals',
          'locale=en; badpair',
          '=noname',
          'bad name=val',
          'a=1\r\nX-Injected: 2',
        ]) {
          expect(
            () => parseCookieHeaderPairs(badHeader),
            throwsA(isA<ValidationError>()),
            reason: 'Expected cookie header "$badHeader" to be rejected',
          );
        }
      },
    );

    test(
      'rejects malformed stored cookie_header value in host constructor',
      () {
        final manifest = _manifest(
          id: 'bad_cookie',
          settings: const <MetadataSettingField>[
            MetadataSettingField(
              key: 'sessionCookies',
              label: 'Session Cookies',
              type: 'secret',
              secret: true,
              inject: MetadataCredentialInjection(
                kind: 'cookie_header',
                name: 'cookie',
              ),
            ),
          ],
        );

        expect(
          () => MetadataExtensionHost(
            id: 'bad_cookie',
            script: 'function* provider() { return {}; }',
            manifest: manifest,
            pool: pool,
            client: MockClient((_) async => http.Response('{}', 200)),
            settings: const <String, Object?>{
              'sessionCookies': 'missing-equals-sign',
            },
          ),
          throwsA(isA<ValidationError>()),
        );
      },
    );

    test('merges JS cookies with injected cookies winning and ignores short values in echo check', () async {
      final observedCookies = <String, String>{};
      final client = MockClient((request) async {
        observedCookies[request.url.host] = request.headers['cookie'] ?? '';
        // Ordinary HTML contains short cookie value "en" — must NOT trigger
        // secret-echo rejection.
        return http.Response(
          '<html lang="en"><body>welcome en</body></html>',
          200,
          headers: <String, String>{'content-type': 'text/html'},
        );
      });

      final redactor = SecretRedactor();
      const rawCookieHeader = 'locale=en; sid=very-long-session-token-9876';
      final manifest = _manifest(
        id: 'cookie_merge',
        hosts: const <String>['api.example.com', 'public.example.org'],
        settings: const <MetadataSettingField>[
          MetadataSettingField(
            key: 'sessionCookies',
            label: 'Session Cookies',
            type: 'secret',
            secret: true,
            inject: MetadataCredentialInjection(
              kind: 'cookie_header',
              name: 'cookie',
              hosts: <String>['api.example.com'],
            ),
          ),
        ],
      );

      final host = MetadataExtensionHost(
        id: 'cookie_merge',
        script: '''
function* provider() {
  yield { host: 'api.example.com', path: '/me', headers: { cookie: 'theme=dark; sid=spoofed-value' } };
  yield { host: 'public.example.org', path: '/public', headers: { cookie: 'theme=dark' } };
  return { ok: true };
}
''',
        manifest: manifest,
        pool: pool,
        client: client,
        redactor: redactor,
        settings: const <String, Object?>{'sessionCookies': rawCookieHeader},
      );
      addTearDown(host.close);

      final result = await host.invoke('browse');
      expect(result['ok'], isTrue);
      expect(
        observedCookies['api.example.com'],
        'theme=dark; sid=very-long-session-token-9876; locale=en',
      );
      expect(observedCookies['public.example.org'], 'theme=dark');
      expect(
        redactor.redactString('leaked very-long-session-token-9876'),
        'leaked [REDACTED]',
      );

      // Long individual cookie value echoed back MUST throw UpstreamError.
      final echoHost = MetadataExtensionHost(
        id: 'cookie_merge',
        script: 'function* provider() { yield { host: "api.example.com", path: "/me" }; return {}; }',
        manifest: manifest,
        pool: pool,
        client: MockClient(
          (_) async => http.Response(
            'oops very-long-session-token-9876',
            200,
            headers: <String, String>{'content-type': 'text/plain'},
          ),
        ),
        settings: const <String, Object?>{'sessionCookies': rawCookieHeader},
      );
      addTearDown(echoHost.close);
      await expectLater(
        echoHost.invoke('browse'),
        throwsA(isA<UpstreamError>()),
      );
    });
  });

  group('manifest.auth.login and invokeLogin', () {
    late ProviderPool pool;

    setUp(() {
      pool = ProviderPool(workers: 1, idle: const Duration(minutes: 5));
    });

    tearDown(() {
      pool.close();
    });

    MetadataExtensionManifest authManifest({
      List<String> hosts = const <String>[
        'login.example.com',
        'www.example.com',
      ],
      List<String> sessionHosts = const <String>[
        'login.example.com',
        'www.example.com',
      ],
      String sessionCookieSettingKey = 'sessionCookies',
      String injectionKind = 'cookie_header',
      String injectionName = 'cookie',
      bool settingSecret = true,
      String operation = 'login',
    }) {
      return MetadataExtensionManifest.fromJson(<String, Object?>{
        'id': 'auth_ext',
        'name': 'Auth Extension',
        'version': '1.0.0',
        'contentRating': 'mixed',
        'hosts': hosts,
        'settings': <Map<String, Object?>>[
          <String, Object?>{
            'key': 'sessionCookies',
            'label': 'Session Cookies',
            'type': settingSecret ? 'secret' : 'text',
            'secret': settingSecret,
            'inject': <String, Object?>{
              'kind': injectionKind,
              'name': injectionName,
              'hosts': hosts,
            },
          },
          <String, Object?>{'key': 'locale', 'label': 'Locale', 'type': 'text'},
        ],
        'auth': <String, Object?>{
          'login': <String, Object?>{
            'label': 'Sign in with account',
            'description': 'Exchanges credentials for session cookies.',
            'operation': operation,
            'fields': const <Map<String, Object?>>[
              <String, Object?>{
                'key': 'username',
                'label': 'Username',
                'type': 'text',
                'required': true,
              },
              <String, Object?>{
                'key': 'password',
                'label': 'Password',
                'type': 'secret',
                'required': true,
              },
            ],
            'sessionCookieSettingKey': sessionCookieSettingKey,
            'sessionHosts': sessionHosts,
          },
        },
      });
    }

    test('validates and round-trips manifest.auth.login', () {
      final manifest = authManifest();
      expect(manifest.authLogin, isNotNull);
      expect(manifest.authLogin!.operation, 'login');
      expect(manifest.authLogin!.fields.length, 2);
      expect(manifest.authLogin!.sessionCookieSettingKey, 'sessionCookies');
      expect(manifest.authLogin!.sessionHosts, <String>[
        'login.example.com',
        'www.example.com',
      ]);

      final reparsed = MetadataExtensionManifest.fromJson(manifest.toJson());
      expect(reparsed.toJson(), manifest.toJson());

      // Rejects missing sessionCookieSettingKey.
      expect(
        () => authManifest(sessionCookieSettingKey: 'missing'),
        throwsA(isA<ValidationError>()),
      );
      // Rejects non-cookie_header target.
      expect(
        () => authManifest(injectionKind: 'cookie', injectionName: 'sid'),
        throwsA(isA<ValidationError>()),
      );
      // Rejects non-secret target.
      expect(
        () => authManifest(settingSecret: false),
        throwsA(isA<ValidationError>()),
      );
      // Rejects sessionHost outside manifest.hosts.
      expect(
        () => authManifest(sessionHosts: const <String>['other.example.net']),
        throwsA(isA<ValidationError>()),
      );
      // Rejects empty sessionHosts.
      expect(
        () => authManifest(sessionHosts: const <String>[]),
        throwsA(isA<ValidationError>()),
      );
    });

    test('substitutes authField in Dart, captures cookies across 302 redirects, never exposes secrets to JS', () async {
      final seenRequests =
          <
            ({
              Uri uri,
              String method,
              String body,
              String cookie,
              String contentType,
            })
          >[];
      final client = _CallbackStreamingClient((request) async {
        final bodyBytes = await request.finalize().toBytes();
        seenRequests.add((
          uri: request.url,
          method: request.method,
          body: utf8.decode(bodyBytes),
          cookie: request.headers['cookie'] ?? '',
          contentType: request.headers['content-type'] ?? '',
        ));
        if (request.url.host == 'login.example.com' &&
            request.url.path == '/signin') {
          return MultiHeaderStreamedResponse(
            Stream<List<int>>.value(utf8.encode('redirect')),
            302,
            headers: <String, String>{
              'content-type': 'text/plain',
              'location': 'https://www.example.com/welcome',
            },
            rawHeaders: <String, List<String>>{
              'content-type': <String>['text/plain'],
              'location': <String>['https://www.example.com/welcome'],
              'set-cookie': <String>[
                'login_sid=login-session-123456; Secure; HttpOnly',
              ],
            },
          );
        }
        return MultiHeaderStreamedResponse(
          Stream<List<int>>.value(utf8.encode('<html>Welcome Alice</html>')),
          200,
          headers: <String, String>{
            'content-type': 'text/html',
            'cf-mitigated': 'none',
          },
          rawHeaders: <String, List<String>>{
            'content-type': <String>['text/html'],
            'cf-mitigated': <String>['none'],
            'set-cookie': <String>[
              'app_sid=app-session-abcdef; Expires=Wed, 21 Oct 2035 07:28:00 GMT; Secure; HttpOnly',
              'locale=ja-jp; Secure',
            ],
          },
        );
      });

      final redactor = SecretRedactor();
      final host = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider(operation, input) {
  const res = yield {
    host: 'login.example.com',
    method: 'POST',
    path: '/signin',
    followRedirects: true,
    headers: { cookie: 'locale=en' },
    form: {
      login_id: { '\$authField': 'username' },
      password: { '\$authField': 'password' },
    },
  };
  const inputSafe =
    Array.isArray(input.authFields) &&
    input.authFields.length === 2 &&
    input.authFields.includes('username') &&
    input.authFields.includes('password') &&
    !JSON.stringify(input).includes('my-super-secret-password') &&
    !JSON.stringify(input).includes('alice@example.com');
  const responseSafe =
    res.status === 200 &&
    res.cfMitigated === 'none' &&
    res.cookieNames.includes('app_sid') &&
    res.cookieNames.includes('locale') &&
    !JSON.stringify(res).includes('app-session-abcdef');
  return {
    ok: inputSafe && responseSafe,
    accountLabel: 'Alice',
  };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: client,
        redactor: redactor,
        settings: const <String, Object?>{'locale': 'ja'},
      );
      addTearDown(host.close);

      final result = await host.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice@example.com',
          'password': 'my-super-secret-password',
        },
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(result.challenge, isFalse);
      expect(result.accountLabel, 'Alice');
      expect(
        result.cookieHeader,
        'app_sid=app-session-abcdef; locale=ja-jp; login_sid=login-session-123456',
      );

      // Verify POST form encoding happened in Dart and 302 converted to GET.
      expect(seenRequests.length, 2);
      expect(seenRequests[0].method, 'POST');
      expect(
        seenRequests[0].contentType,
        contains('application/x-www-form-urlencoded'),
      );
      expect(
        seenRequests[0].body,
        'login_id=alice%40example.com&password=my-super-secret-password',
      );
      expect(seenRequests[0].cookie, 'locale=en');
      expect(seenRequests[1].method, 'GET');
      expect(seenRequests[1].body, isEmpty);
      expect(seenRequests[1].uri.toString(), 'https://www.example.com/welcome');
      // login.example.com cookie must NOT leak to www.example.com on redirect.
      expect(seenRequests[1].cookie, isNot(contains('login-session-123456')));

      // Redactor knows both password and captured session cookies.
      expect(
        redactor.redactString(
          'leak my-super-secret-password app-session-abcdef',
        ),
        'leak [REDACTED] [REDACTED]',
      );
    });

    test('stops cross-host redirects without leaking cookies and reports challenge failures', () async {
      final seenHosts = <String>[];
      final client = MockClient.streaming((request, _) async {
        seenHosts.add(request.url.host);
        return MultiHeaderStreamedResponse(
          Stream<List<int>>.value(utf8.encode('moved')),
          302,
          headers: <String, String>{
            'content-type': 'text/plain',
            'location': 'https://evil.example.net/capture?secret=1',
            'cf-mitigated': 'challenge',
          },
          rawHeaders: <String, List<String>>{
            'content-type': <String>['text/plain'],
            'location': <String>['https://evil.example.net/capture?secret=1'],
            'cf-mitigated': <String>['challenge'],
            'set-cookie': <String>['sid=should-not-leak-12345; Secure'],
          },
        );
      });

      final host = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  const res = yield {
    host: 'login.example.com',
    method: 'POST',
    path: '/signin',
    followRedirects: true,
    form: {
      login_id: { '\$authField': 'username' },
      password: { '\$authField': 'password' },
    },
  };
  return {
    ok: false,
    challenge: res.cfMitigated === 'challenge',
    message: res.location,
  };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: client,
      );
      addTearDown(host.close);

      final result = await host.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );

      expect(seenHosts, <String>['login.example.com']);
      expect(result.ok, isFalse);
      expect(result.challenge, isTrue);
      expect(result.message, 'https://evil.example.net/capture');
      expect(result.cookieHeader, isNull);
    });

    test('rejects missing auth.login, missing credentials, unknown authField, and echoed password', () async {
      final noAuthHost = MetadataExtensionHost(
        id: 'no_auth',
        script: 'function* provider() { return { ok: true }; }',
        manifest: _manifest(id: 'no_auth'),
        pool: pool,
        client: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(noAuthHost.close);
      await expectLater(
        noAuthHost.invokeLogin(credentials: const <String, String>{}),
        throwsA(isA<ValidationError>()),
      );

      final host = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  yield {
    host: 'login.example.com',
    method: 'POST',
    path: '/signin',
    form: { bad: { '\$authField': 'nope' } },
  };
  return { ok: true };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(host.close);
      await expectLater(
        host.invokeLogin(
          credentials: const <String, String>{'username': 'alice'},
        ),
        throwsA(isA<ValidationError>()),
      );
      await expectLater(
        host.invokeLogin(
          credentials: const <String, String>{
            'username': 'alice',
            'password': 'secret-password-xyz',
          },
        ),
        throwsA(isA<ValidationError>()),
      );

      final echoHost = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  yield {
    host: 'login.example.com',
    method: 'POST',
    path: '/signin',
    form: {
      login_id: { '\$authField': 'username' },
      password: { '\$authField': 'password' },
    },
  };
  return { ok: true };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: MockClient(
          (_) async => http.Response(
            'error echoing secret-password-xyz',
            401,
            headers: <String, String>{'content-type': 'text/plain'},
          ),
        ),
      );
      addTearDown(echoHost.close);
      await expectLater(
        echoHost.invokeLogin(
          credentials: const <String, String>{
            'username': 'alice',
            'password': 'secret-password-xyz',
          },
        ),
        throwsA(isA<UpstreamError>()),
      );
    });

    test('returns failure when ok: true yields no session cookies', () async {
      final host = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  yield { host: 'login.example.com', method: 'GET', path: '/check' };
  return { ok: true };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: MockClient(
          (_) async => http.Response(
            'ok',
            200,
            headers: <String, String>{'content-type': 'text/plain'},
          ),
        ),
      );
      addTearDown(host.close);

      final result = await host.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );
      expect(result.ok, isFalse);
      expect(result.cookieHeader, isNull);
    });

    test('forwards Domain=.dlsite.com cookies across allowlisted hosts during invokeLogin', () async {
      final seenPlayCookies = <String>[];
      final manifest = MetadataExtensionManifest.fromJson(<String, Object?>{
        'id': 'dlsite_auth',
        'name': 'DLsite Auth Fixture',
        'version': '1.0.0',
        'contentRating': 'mixed',
        'hosts': const <String>[
          'login.dlsite.com',
          'www.dlsite.com',
          'play.dlsite.com',
        ],
        'settings': const <Map<String, Object?>>[
          <String, Object?>{
            'key': 'sessionCookies',
            'label': 'Session Cookies',
            'type': 'secret',
            'secret': true,
            'inject': <String, Object?>{
              'kind': 'cookie_header',
              'name': 'cookie',
              'hosts': <String>['www.dlsite.com', 'play.dlsite.com'],
            },
          },
        ],
        'auth': const <String, Object?>{
          'login': <String, Object?>{
            'label': 'Sign in',
            'operation': 'login',
            'fields': <Map<String, Object?>>[
              <String, Object?>{
                'key': 'username',
                'label': 'Username',
                'type': 'text',
                'required': true,
              },
              <String, Object?>{
                'key': 'password',
                'label': 'Password',
                'type': 'secret',
                'required': true,
              },
            ],
            'sessionCookieSettingKey': 'sessionCookies',
            'sessionHosts': <String>['www.dlsite.com', 'play.dlsite.com'],
          },
        },
      });

      final client = _CallbackStreamingClient((request) async {
        if (request.url.host == 'login.dlsite.com') {
          return MultiHeaderStreamedResponse(
            Stream<List<int>>.value(utf8.encode('ok')),
            200,
            headers: const <String, String>{'content-type': 'text/plain'},
            rawHeaders: const <String, List<String>>{
              'content-type': <String>['text/plain'],
              'set-cookie': <String>[
                'sid=abc; Domain=.dlsite.com; Secure; Path=/',
              ],
            },
          );
        }
        seenPlayCookies.add(request.headers['cookie'] ?? '');
        return MultiHeaderStreamedResponse(
          Stream<List<int>>.value(utf8.encode('ok')),
          200,
          headers: const <String, String>{'content-type': 'text/plain'},
          rawHeaders: const <String, List<String>>{
            'content-type': <String>['text/plain'],
          },
        );
      });

      final host = MetadataExtensionHost(
        id: 'dlsite_auth',
        script: '''
function* provider() {
  yield { host: 'login.dlsite.com', method: 'POST', path: '/login', form: { u: { '\$authField': 'username' }, p: { '\$authField': 'password' } } };
  yield { host: 'play.dlsite.com', method: 'GET', path: '/me' };
  return { ok: true };
}
''',
        manifest: manifest,
        pool: pool,
        client: client,
      );
      addTearDown(host.close);

      final result = await host.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );

      expect(result.ok, isTrue);
      expect(seenPlayCookies, <String>['sid=abc']);
      expect(result.cookieHeader, 'sid=abc');
    });

    test('strips auth/proxy/JS cookies on cross-host 302 and preserves host-scoped jar cookies', () async {
      final seenRequests =
          <
            ({
              Uri uri,
              String? authorization,
              String? proxyAuthorization,
              String? cookie,
            })
          >[];
      final client = _CallbackStreamingClient((request) async {
        seenRequests.add((
          uri: request.url,
          authorization: request.headers['authorization'],
          proxyAuthorization: request.headers['proxy-authorization'],
          cookie: request.headers['cookie'],
        ));
        if (request.url.host == 'login.example.com') {
          return MultiHeaderStreamedResponse(
            Stream<List<int>>.value(utf8.encode('redirect')),
            302,
            headers: const <String, String>{
              'content-type': 'text/plain',
              'location': 'https://www.example.com/after?token=secret-query',
            },
            rawHeaders: const <String, List<String>>{
              'content-type': <String>['text/plain'],
              'location': <String>[
                'https://www.example.com/after?token=secret-query',
              ],
              'set-cookie': <String>[
                'shared=yes; Domain=.example.com; Secure; Path=/',
              ],
            },
          );
        }
        return MultiHeaderStreamedResponse(
          Stream<List<int>>.value(utf8.encode('done')),
          200,
          headers: const <String, String>{'content-type': 'text/plain'},
          rawHeaders: const <String, List<String>>{
            'content-type': <String>['text/plain'],
          },
        );
      });

      final host = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  const res = yield {
    host: 'login.example.com',
    method: 'GET',
    path: '/start',
    followRedirects: true,
    headers: {
      authorization: 'Bearer js-token',
      cookie: 'js_only=leak',
    },
  };
  return {
    ok: res.finalUrl === 'https://www.example.com/after',
    message: res.finalUrl,
  };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: client,
      );
      addTearDown(host.close);

      final result = await host.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(seenRequests, hasLength(2));
      expect(seenRequests[0].authorization, 'Bearer js-token');
      expect(seenRequests[0].proxyAuthorization, isNull);
      expect(seenRequests[0].cookie, 'js_only=leak');
      expect(seenRequests[1].authorization, isNull);
      expect(seenRequests[1].proxyAuthorization, isNull);
      expect(seenRequests[1].cookie, 'shared=yes');
    });

    test('stops cross-host 307 and 308 redirects with authField body without following', () async {
      for (final status in const <int>[307, 308]) {
        final seenHosts = <String>[];
        final client = _CallbackStreamingClient((request) async {
          seenHosts.add(request.url.host);
          return MultiHeaderStreamedResponse(
            Stream<List<int>>.value(utf8.encode('temp redirect')),
            status,
            headers: const <String, String>{
              'content-type': 'text/plain',
              'location': 'https://www.example.com/replay',
            },
            rawHeaders: const <String, List<String>>{
              'content-type': <String>['text/plain'],
              'location': <String>['https://www.example.com/replay'],
            },
          );
        });

        final host = MetadataExtensionHost(
          id: 'auth_ext',
          script: '''
function* provider() {
  const res = yield {
    host: 'login.example.com',
    method: 'POST',
    path: '/signin',
    followRedirects: true,
    form: {
      login_id: { '\$authField': 'username' },
      password: { '\$authField': 'password' },
    },
  };
  return {
    ok: false,
    message: res.status + ':' + res.finalUrl + ':' + res.location,
  };
}
''',
          manifest: authManifest(),
          pool: pool,
          client: client,
        );
        addTearDown(host.close);

        final result = await host.invokeLogin(
          credentials: const <String, String>{
            'username': 'alice',
            'password': 'secret-password-xyz',
          },
        );
        expect(seenHosts, <String>['login.example.com']);
        expect(
          result.message,
          '$status:https://login.example.com/signin:https://www.example.com/replay',
        );
      }
    });

    test('omits finalUrl when a secret appears in the final path and preserves same-host redirect query params', () async {
      final secretHost = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  const res = yield {
    host: 'login.example.com',
    method: 'GET',
    path: '/start',
    followRedirects: true,
  };
  return {
    ok: false,
    message: ('finalUrl' in res) ? res.finalUrl : 'omitted',
  };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: _CallbackStreamingClient((request) async {
          if (request.url.path == '/start') {
            return MultiHeaderStreamedResponse(
              Stream<List<int>>.value(utf8.encode('redirect')),
              302,
              headers: const <String, String>{
                'content-type': 'text/plain',
                'location': 'https://login.example.com/u/secret-password-xyz',
              },
              rawHeaders: const <String, List<String>>{
                'content-type': <String>['text/plain'],
                'location': <String>[
                  'https://login.example.com/u/secret-password-xyz',
                ],
              },
            );
          }
          return MultiHeaderStreamedResponse(
            Stream<List<int>>.value(utf8.encode('ok')),
            200,
            headers: const <String, String>{'content-type': 'text/plain'},
            rawHeaders: const <String, List<String>>{
              'content-type': <String>['text/plain'],
            },
          );
        }),
      );
      addTearDown(secretHost.close);

      final secretResult = await secretHost.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );
      expect(secretResult.message, 'omitted');

      final queryManifest = MetadataExtensionManifest.fromJson(
        <String, Object?>{
          'id': 'query_auth',
          'name': 'Query Auth Fixture',
          'version': '1.0.0',
          'contentRating': 'mixed',
          'hosts': const <String>['login.example.com'],
          'settings': const <Map<String, Object?>>[
            <String, Object?>{
              'key': 'sessionCookies',
              'label': 'Session Cookies',
              'type': 'secret',
              'secret': true,
              'inject': <String, Object?>{
                'kind': 'cookie_header',
                'name': 'cookie',
                'hosts': <String>['login.example.com'],
              },
            },
            <String, Object?>{
              'key': 'apiKey',
              'label': 'API Key',
              'type': 'secret',
              'secret': true,
              'inject': <String, Object?>{
                'kind': 'query',
                'name': 'api_key',
                'hosts': <String>['login.example.com'],
              },
            },
          ],
          'auth': const <String, Object?>{
            'login': <String, Object?>{
              'label': 'Sign in',
              'operation': 'login',
              'fields': <Map<String, Object?>>[
                <String, Object?>{
                  'key': 'username',
                  'label': 'Username',
                  'type': 'text',
                  'required': true,
                },
                <String, Object?>{
                  'key': 'password',
                  'label': 'Password',
                  'type': 'secret',
                  'required': true,
                },
              ],
              'sessionCookieSettingKey': 'sessionCookies',
              'sessionHosts': <String>['login.example.com'],
            },
          },
        },
      );

      final seenUris = <Uri>[];
      final queryHost = MetadataExtensionHost(
        id: 'query_auth',
        script: '''
function* provider() {
  const res = yield {
    host: 'login.example.com',
    method: 'GET',
    path: '/step1',
    followRedirects: true,
  };
  return { ok: true, accountLabel: res.finalUrl };
}
''',
        manifest: queryManifest,
        pool: pool,
        settings: const <String, Object?>{'apiKey': 'inj-key-123'},
        client: _CallbackStreamingClient((request) async {
          seenUris.add(request.url);
          if (request.url.path == '/step1') {
            return MultiHeaderStreamedResponse(
              Stream<List<int>>.value(utf8.encode('redirect')),
              302,
              headers: const <String, String>{
                'content-type': 'text/plain',
                'location': 'https://login.example.com/step2?keep=1&mode=fast',
              },
              rawHeaders: const <String, List<String>>{
                'content-type': <String>['text/plain'],
                'location': <String>[
                  'https://login.example.com/step2?keep=1&mode=fast',
                ],
                'set-cookie': <String>['sid=ok-123; Secure; Path=/'],
              },
            );
          }
          return MultiHeaderStreamedResponse(
            Stream<List<int>>.value(utf8.encode('done')),
            200,
            headers: const <String, String>{'content-type': 'text/plain'},
            rawHeaders: const <String, List<String>>{
              'content-type': <String>['text/plain'],
            },
          );
        }),
      );
      addTearDown(queryHost.close);

      final queryResult = await queryHost.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );
      expect(queryResult.ok, isTrue);
      expect(queryResult.accountLabel, 'https://login.example.com/step2');
      expect(seenUris[1].queryParameters, <String, String>{
        'keep': '1',
        'mode': 'fast',
        'api_key': 'inj-key-123',
      });
    });

    test('rejects backslash in redirect Location header', () async {
      final seenUris = <Uri>[];
      final host = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  const res = yield {
    host: 'login.example.com',
    method: 'GET',
    path: '/start',
    followRedirects: true,
  };
  return {
    ok: false,
    message: ('location' in res) ? res.location : 'no-location',
  };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: _CallbackStreamingClient((request) async {
          seenUris.add(request.url);
          return MultiHeaderStreamedResponse(
            Stream<List<int>>.value(utf8.encode('redirect')),
            302,
            headers: const <String, String>{
              'content-type': 'text/plain',
              'location': r'https://login.example.com\@evil.example.net/',
            },
            rawHeaders: const <String, List<String>>{
              'content-type': <String>['text/plain'],
              'location': <String>[
                r'https://login.example.com\@evil.example.net/',
              ],
            },
          );
        }),
      );
      addTearDown(host.close);

      final result = await host.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );
      expect(seenUris, hasLength(1));
      expect(result.message, 'no-location');
    });

    test('parses comma-containing Expires and mixed-case Set-Cookie headers on plain StreamedResponse', () async {
      final futureExpiryA = HttpDate.format(
        DateTime.now().toUtc().add(const Duration(days: 30)),
      );
      final futureExpiryB = HttpDate.format(
        DateTime.now().toUtc().add(const Duration(days: 31)),
      );
      final host = MetadataExtensionHost(
        id: 'auth_ext',
        script: '''
function* provider() {
  const res = yield {
    host: 'login.example.com',
    method: 'POST',
    path: '/signin',
    form: { user: { \$authField: 'username' }, pass: { \$authField: 'password' } },
  };
  return {
    ok: res.status === 200,
    cookieNames: res.cookieNames,
  };
}
''',
        manifest: authManifest(),
        pool: pool,
        client: _CallbackStreamingClient((request) async {
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('ok')),
            200,
            headers: <String, String>{
              'content-type': 'text/plain',
              'Set-Cookie':
                  'sid="abc,fake=1"; Expires=$futureExpiryA; Path=/; Secure, '
                  'pref=dark; Expires=$futureExpiryB; Path=/; Secure',
            },
          );
        }),
      );
      addTearDown(host.close);

      final result = await host.invokeLogin(
        credentials: const <String, String>{
          'username': 'alice',
          'password': 'secret-password-xyz',
        },
      );
      expect(result.ok, isTrue);
      expect(result.cookieHeader, 'pref=dark; sid="abc,fake=1"');
    });
  });
}

Future<String> _readProviderScript(String id) async {
  final dir = await ProviderExtension.directory();
  return File.fromUri(dir.uri.resolve('$id.js')).readAsString();
}

final class _CallbackStreamingClient extends http.BaseClient {
  _CallbackStreamingClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}
