import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pointycastle/export.dart';
import 'package:test/test.dart';
import 'package:uniseerr/src/clients/anilist_client.dart';
import 'package:uniseerr/src/clients/jellyfin_client.dart';
import 'package:uniseerr/src/clients/komga_client.dart';
import 'package:uniseerr/src/clients/notification_client.dart';
import 'package:uniseerr/src/clients/oidc_client.dart';
import 'package:uniseerr/src/clients/radarr_client.dart';
import 'package:uniseerr/src/clients/scryer_client.dart';
import 'package:uniseerr/src/clients/shoko_client.dart';
import 'package:uniseerr/src/clients/sonarr_client.dart';
import 'package:uniseerr/src/clients/tmdb_client.dart';
import 'package:uniseerr/src/domain/media_identity.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

FortunaRandom _deterministicRandom() {
  final seed = Uint8List.fromList(List<int>.generate(32, (index) => index + 1));
  return FortunaRandom()..seed(KeyParameter(seed));
}

AsymmetricKeyPair<RSAPublicKey, RSAPrivateKey> _generateRsaKeyPair() {
  final generator = RSAKeyGenerator()
    ..init(
      ParametersWithRandom(
        RSAKeyGeneratorParameters(BigInt.from(65537), 2048, 64),
        _deterministicRandom(),
      ),
    );
  return generator.generateKeyPair();
}

AsymmetricKeyPair<ECPublicKey, ECPrivateKey> _generateEcKeyPair() {
  final generator = ECKeyGenerator()
    ..init(
      ParametersWithRandom(
        ECKeyGeneratorParameters(ECDomainParameters('prime256v1')),
        _deterministicRandom(),
      ),
    );
  return generator.generateKeyPair();
}

Uint8List _bigIntToFixedBytes(BigInt value, int length) {
  final bytes = Uint8List(length);
  var remaining = value;
  for (var index = length - 1; index >= 0; index--) {
    bytes[index] = (remaining & BigInt.from(0xff)).toInt();
    remaining >>= 8;
  }
  return bytes;
}

Uint8List _bigIntToMinimalBytes(BigInt value) {
  if (value == BigInt.zero) {
    return Uint8List.fromList(<int>[0]);
  }
  final hex = value.toRadixString(16);
  final padded = hex.length.isOdd ? '0$hex' : hex;
  final bytes = Uint8List(padded.length ~/ 2);
  for (var index = 0; index < bytes.length; index++) {
    bytes[index] = int.parse(
      padded.substring(index * 2, index * 2 + 2),
      radix: 16,
    );
  }
  return bytes;
}

String _b64Url(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

String _signRs256Jwt({
  required Map<String, Object?> header,
  required Map<String, Object?> payload,
  required RSAPrivateKey privateKey,
}) {
  final headerSegment = _b64Url(utf8.encode(jsonEncode(header)));
  final payloadSegment = _b64Url(utf8.encode(jsonEncode(payload)));
  final signingInput = '$headerSegment.$payloadSegment';
  final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
    ..init(true, PrivateKeyParameter<RSAPrivateKey>(privateKey));
  final signature = signer.generateSignature(
    Uint8List.fromList(ascii.encode(signingInput)),
  );
  return '$signingInput.${_b64Url(signature.bytes)}';
}

String _signEs256Jwt({
  required Map<String, Object?> header,
  required Map<String, Object?> payload,
  required ECPrivateKey privateKey,
}) {
  final headerSegment = _b64Url(utf8.encode(jsonEncode(header)));
  final payloadSegment = _b64Url(utf8.encode(jsonEncode(payload)));
  final signingInput = '$headerSegment.$payloadSegment';
  final signer = ECDSASigner(SHA256Digest())
    ..init(
      true,
      ParametersWithRandom(
        PrivateKeyParameter<ECPrivateKey>(privateKey),
        _deterministicRandom(),
      ),
    );
  final signature = signer.generateSignature(
    Uint8List.fromList(ascii.encode(signingInput)),
  ) as ECSignature;
  final raw = Uint8List(64)
    ..setRange(0, 32, _bigIntToFixedBytes(signature.r, 32))
    ..setRange(32, 64, _bigIntToFixedBytes(signature.s, 32));
  return '$signingInput.${_b64Url(raw)}';
}

void main() {
  group('ServiceHttpClient', () {
    test('rejects malformed base URLs and redacts secrets on error', () {
      expect(
        () => ServiceHttpClient.normalizeServiceBaseUri(
          'http://user:pass@radarr:7878',
        ),
        throwsArgumentError,
      );
      expect(
        () => ServiceHttpClient.normalizeServiceBaseUri(
          r'http://radarr\evil:7878',
        ),
        throwsArgumentError,
      );
      expect(
        () => ServiceHttpClient.normalizeServiceBaseUri('http://radarr:99999'),
        throwsArgumentError,
      );
      expect(
        () => ServiceHttpClient.normalizeServiceBaseUri('ftp://radarr:7878'),
        throwsArgumentError,
      );

      final redactor = SecretRedactor(<String>['super-secret-token']);
      final client = ServiceHttpClient(
        baseUrl: 'http://radarr:7878/sub',
        serviceName: 'Radarr',
        redactor: redactor,
        httpClient: MockClient((request) async {
          expect(request.url.path, '/sub/api/v3/movie');
          return http.Response('denied super-secret-token', 401);
        }),
      );
      expect(
        () => client.sendJson('GET', '/api/v3/movie'),
        throwsA(
          isA<UnauthorizedError>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('[REDACTED]'),
              isNot(contains('super-secret-token')),
            ),
          ),
        ),
      );
    });

    test('forwards maxResponseBytes to default NoRedirectHttpClient', () {
      final defaultClient = ServiceHttpClient(
        baseUrl: 'http://radarr:7878',
        serviceName: 'Radarr',
      );
      final customClient = ServiceHttpClient(
        baseUrl: 'http://radarr:7878',
        serviceName: 'Radarr',
        maxResponseBytes: 4096,
      );
      try {
        expect(defaultClient.httpClient, isA<NoRedirectHttpClient>());
        expect(
          (defaultClient.httpClient as NoRedirectHttpClient).maxResponseBytes,
          ServiceHttpClient.defaultMaxResponseBytes,
        );
        expect(
          (customClient.httpClient as NoRedirectHttpClient).maxResponseBytes,
          4096,
        );
        expect(
          () => ServiceHttpClient(
            baseUrl: 'http://radarr:7878',
            serviceName: 'Radarr',
            maxResponseBytes: 0,
          ),
          throwsArgumentError,
        );
      } finally {
        defaultClient.close();
        customClient.close();
      }
    });
  });

  group('TmdbClient', () {
    test(
      'enforces include_adult=false and filters adult items when disallowed',
      () async {
        final requestedIncludeAdult = <String?>[];
        final client = TmdbClient(
          apiKey: 'tmdb-key-1234',
          httpClient: MockClient((request) async {
            requestedIncludeAdult.add(
              request.url.queryParameters['include_adult'],
            );
            if (request.url.path == '/3/discover/movie') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'results': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 1,
                      'title': 'Safe Movie',
                      'adult': false,
                      'poster_path': '/safe.jpg',
                    },
                    <String, Object?>{
                      'id': 2,
                      'title': 'Adult Movie',
                      'adult': true,
                      'poster_path': '/adult.jpg',
                    },
                  ],
                }),
                200,
              );
            }
            if (request.url.path == '/3/search/multi') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'results': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 10,
                      'media_type': 'person',
                      'name': 'Actor',
                    },
                    <String, Object?>{
                      'id': 20,
                      'media_type': 'tv',
                      'name': 'Example Show',
                      'adult': false,
                    },
                  ],
                }),
                200,
              );
            }
            if (request.url.path == '/3/movie/2') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'id': 2,
                  'title': 'Adult Movie',
                  'adult': true,
                }),
                200,
              );
            }
            return http.Response('{}', 404);
          }),
        );

        final sfwMovies = await client.discoverMovies();
        expect(requestedIncludeAdult.first, 'false');
        expect(sfwMovies.map((item) => item.id.externalId), const <String>[
          '1',
        ]);

        final adultAllowedMovies = await client.discoverMovies(
          allowAdult: true,
        );
        expect(requestedIncludeAdult[1], 'true');
        expect(adultAllowedMovies, hasLength(2));
        expect(adultAllowedMovies[1].isAdult, isTrue);

        final search = await client.searchMulti(query: 'example');
        expect(search, hasLength(1));
        expect(search.first.id.mediaType, MediaType.tv);

        await expectLater(
          client.getMovieDetail(2, allowAdult: false),
          throwsA(isA<ForbiddenError>()),
        );
        final detail = await client.getMovieDetail(2, allowAdult: true);
        expect(detail.isAdult, isTrue);
      },
    );
  });

  group('AniListClient', () {
    test(
      'gates adult content for anime and manga via GraphQL variables',
      () async {
        final capturedVariables = <Map<String, Object?>>[];
        final client = AniListClient(
          httpClient: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            capturedVariables.add(
              Map<String, Object?>.from(body['variables'] as Map),
            );
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'Page': <String, Object?>{
                    'media': <Map<String, Object?>>[
                      <String, Object?>{
                        'id': 101,
                        'type': 'MANGA',
                        'isAdult': false,
                        'title': <String, Object?>{'english': 'Safe Manga'},
                        'coverImage': <String, Object?>{
                          'large': 'https://s4.anilist.co/safe.jpg',
                        },
                      },
                      <String, Object?>{
                        'id': 202,
                        'type': 'MANGA',
                        'isAdult': true,
                        'title': <String, Object?>{'english': 'Adult Manga'},
                      },
                    ],
                  },
                },
              }),
              200,
            );
          }),
        );

        final sfw = await client.discover(mediaType: MediaType.manga);
        expect(capturedVariables.first['type'], 'MANGA');
        expect(capturedVariables.first['isAdult'], isFalse);
        expect(sfw, hasLength(1));

        final adultAllowed = await client.search(
          mediaType: MediaType.anime,
          query: 'test',
          allowAdult: true,
        );
        expect(capturedVariables[1]['type'], 'ANIME');
        expect(capturedVariables[1].containsKey('isAdult'), isFalse);
        expect(adultAllowed, hasLength(2));

        await expectLater(
          client.discover(mediaType: MediaType.movie),
          throwsA(isA<ValidationError>()),
        );
      },
    );
  });

  group('Arr, Scryer, and media server clients', () {
    test('RadarrClient, SonarrClient, and ScryerClient call expected endpoints and auth headers', () async {
      final radarr = RadarrClient(
        baseUrl: 'http://radarr.internal:7878',
        apiKey: 'radarr-key',
        httpClient: MockClient((request) async {
          expect(request.headers['x-api-key'], 'radarr-key');
          return switch ((request.method, request.url.path)) {
            ('GET', '/api/v3/system/status') => http.Response(
              jsonEncode(<String, Object?>{
                'appName': 'Radarr',
                'version': '5.0.0',
              }),
              200,
            ),
            ('GET', '/api/v3/rootfolder') => http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 1, 'path': '/movies'},
              ]),
              200,
            ),
            ('GET', '/api/v3/qualityprofile') => http.Response(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{'id': 4, 'name': 'HD-1080p'},
              ]),
              200,
            ),
            ('POST', '/api/v3/movie') => http.Response(
              jsonEncode(<String, Object?>{
                'id': 9,
                'title': 'Added Movie',
                'tmdbId': 555,
                'monitored': true,
                'hasFile': false,
              }),
              201,
            ),
            _ => http.Response('[]', 200),
          };
        }),
      );
      expect((await radarr.getSystemStatus()).appName, 'Radarr');
      expect((await radarr.getRootFolders()).single.path, '/movies');
      expect((await radarr.getQualityProfiles()).single.id, 4);
      final addedMovie = await radarr.addMovie(
        tmdbId: 555,
        title: 'Added Movie',
        rootFolderPath: '/movies',
        qualityProfileId: 4,
      );
      expect(addedMovie.id, 9);

      final sonarr = SonarrClient(
        baseUrl: 'http://sonarr.internal:8989',
        apiKey: 'sonarr-key',
        httpClient: MockClient((request) async {
          expect(request.headers['x-api-key'], 'sonarr-key');
          if (request.method == 'POST' &&
              request.url.path == '/api/v3/series') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'id': 12,
                'title': 'Added Show',
                'tvdbId': 777,
                'monitored': true,
                'statistics': <String, Object?>{
                  'episodeFileCount': 0,
                  'episodeCount': 10,
                },
              }),
              201,
            );
          }
          return http.Response('[]', 200);
        }),
      );
      final addedSeries = await sonarr.addSeries(
        tvdbId: 777,
        title: 'Added Show',
        rootFolderPath: '/tv',
        qualityProfileId: 4,
      );
      expect(addedSeries.hasFiles, isFalse);

      final scryer = ScryerClient(
        baseUrl: 'http://scryer.internal:8080',
        apiKey: 'scryer-bearer',
        httpClient: MockClient((request) async {
          expect(request.headers['authorization'], 'Bearer scryer-bearer');
          if (request.url.path == '/health') {
            return http.Response('ok', 200);
          }
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final query = body['query'] as String;
          final variables = body['variables'] as Map<String, Object?>?;
          if (query.contains('addTitleAndQueueDownload')) {
            final input = variables!['input'] as Map<String, Object?>;
            expect(input['facet'], 'ANIME');
            expect(input['tmdbId'], 1234);
            expect(input.containsKey('anilistId'), isFalse);
            expect(input.containsKey('rootFolderPath'), isFalse);
            expect(
              input['externalIds'],
              contains(
                equals(<String, Object?>{
                  'source': 'anilist',
                  'value': '21507',
                }),
              ),
            );
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'addTitleAndQueueDownload': <String, Object?>{
                    'title': <String, Object?>{
                      'id': 't-2',
                      'name': 'Queued Show',
                    },
                    'downloadJobId': 'job-1',
                  },
                },
              }),
              200,
            );
          }
          expect(query, contains(r'$facet: MediaFacetValue'));
          expect(variables?['facet'], anyOf(isNull, 'ANIME'));
          final offset = (variables?['offset'] as int?) ?? 0;
          if (offset == 0) {
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'titles': <String, Object?>{
                    'hasMore': true,
                    'totalCount': 2,
                    'items': <Map<String, Object?>>[
                      <String, Object?>{
                        'id': 't-1',
                        'name': 'Show 1',
                        'facet': 'SERIES',
                        'monitored': true,
                        'sizeBytes': 1024,
                        'episodesOnDisk': 1,
                        'episodesOwned': 1,
                        'episodesTotal': 12,
                        'externalIds': <Map<String, Object?>>[
                          <String, Object?>{'source': 'tvdb', 'value': '777'},
                          <String, Object?>{
                            'source': 'anilist',
                            'value': '100',
                          },
                          <String, Object?>{
                            'source': 'anilist',
                            'value': '101',
                          },
                        ],
                      },
                    ],
                  },
                },
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'titles': <String, Object?>{
                  'hasMore': false,
                  'totalCount': 2,
                  'items': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 't-2',
                      'name': 'Monitored Only',
                      'facet': 'ANIME',
                      'monitored': true,
                      'sizeBytes': 0,
                      'episodesOnDisk': 0,
                      'episodesOwned': 0,
                      'episodesTotal': 12,
                      'externalIds': const <Map<String, Object?>>[],
                    },
                  ],
                },
              },
            }),
            200,
          );
        }),
      );
      expect(await scryer.getHealth(), isTrue);
      final titles = await scryer.getTitles(facet: 'anime');
      expect(titles, hasLength(2));
      expect(titles[0].tvdbId, '777');
      expect(titles[0].anilistId, '100');
      expect(titles[0].externalIdsBySource['anilist'], <String>['100', '101']);
      expect(titles[0].hasFiles, isTrue);
      expect(titles[1].hasFiles, isFalse);
      expect(
        (await scryer.addTitleAndQueueDownload(
          name: 'Queued Show',
          facet: 'anime',
          tmdbId: '1234',
          anilistId: '21507',
          rootFolderPath: '/ignored',
        )).queued,
        isTrue,
      );

      // Guard against infinite/200-page loops when Scryer returns hasMore=true with empty items.
      var emptyPageCalls = 0;
      final emptyScryer = ScryerClient(
        baseUrl: 'http://scryer.internal:8080',
        apiKey: 'scryer-key',
        httpClient: MockClient((request) async {
          emptyPageCalls += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'titles': <String, Object?>{
                  'hasMore': true,
                  'totalCount': 10,
                  'items': const <Object?>[],
                },
              },
            }),
            200,
          );
        }),
      );
      expect(await emptyScryer.getTitles(), isEmpty);
      expect(emptyPageCalls, 1);
    });

    test('JellyfinClient, KomgaClient, and ShokoClient parse libraries and build deep links', () async {
      final jellyfin = JellyfinClient(
        baseUrl: 'http://jellyfin.internal:8096',
        publicUrl: 'https://watch.example.com',
        apiKey: 'jf-key',
        httpClient: MockClient((request) async {
          expect(
            request.headers['authorization'],
            'MediaBrowser Token="jf-key"',
          );
          return http.Response(
            jsonEncode(<String, Object?>{
              'Items': <Map<String, Object?>>[
                <String, Object?>{
                  'Id': 'abc123',
                  'Name': 'Movie',
                  'Type': 'Movie',
                  'ProviderIds': <String, Object?>{'Tmdb': '42'},
                },
              ],
            }),
            200,
          );
        }),
      );
      final jellyfinItems = await jellyfin.listItems();
      expect(
        jellyfinItems.single.playbackUrl,
        'https://watch.example.com/web/index.html#!/details?id=abc123',
      );
      expect(jellyfinItems.single.providerIds['tmdb'], '42');

      final komga = KomgaClient(
        baseUrl: 'http://komga.internal:25600',
        publicUrl: 'https://read.example.com',
        apiKey: 'komga-key',
        httpClient: MockClient((request) async {
          expect(request.headers['x-api-key'], 'komga-key');
          return http.Response(
            jsonEncode(<String, Object?>{
              'content': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 's1',
                  'name': 'Oneshot',
                  'libraryId': 'lib1',
                  'oneshot': true,
                  'booksCount': 1,
                },
              ],
            }),
            200,
          );
        }),
      );
      final komgaSeries = await komga.listSeries();
      expect(
        komgaSeries.single.playbackUrl,
        'https://read.example.com/oneshot/s1',
      );
      expect(komga.buildBookUrl('b9'), 'https://read.example.com/book/b9');

      final shoko = ShokoClient(
        baseUrl: 'http://shoko.internal:8111',
        publicUrl: 'https://anime.example.com',
        apiKey: 'shoko-key',
        httpClient: MockClient((request) async {
          expect(request.headers['apikey'], 'shoko-key');
          if (request.url.path == '/api/v3/User/Current') {
            return http.Response(
              jsonEncode(<String, Object?>{'ID': 1, 'Username': 'admin'}),
              200,
            );
          }
          expect(request.url.path, '/api/v3/Series');
          expect(request.url.queryParameters['pageSize'], '100');
          return http.Response(
            jsonEncode(<String, Object?>{
              'List': <Map<String, Object?>>[
                <String, Object?>{
                  'Name': 'Anime',
                  'Size': 12,
                  'IDs': <String, Object?>{
                    'ID': 7,
                    'AniDB': 1234,
                    'TvDB': <int>[999],
                    'TMDB': <String, Object?>{
                      'Show': <int>[50],
                    },
                  },
                },
              ],
            }),
            200,
          );
        }),
      );
      final shokoUser = await shoko.getCurrentUser();
      expect(shokoUser['Username'], 'admin');
      final shokoSeries = await shoko.listSeries();
      expect(
        shokoSeries.single.playbackUrl,
        'https://anime.example.com/webui/collection/series/7',
      );
      expect(shokoSeries.single.anidbId, 1234);
      expect(shokoSeries.single.tmdbShowIds, const <int>[50]);
    });
  });

  group('OidcClient', () {
    test(
      'generates PKCE S256 pairs and verifies real RS256 and ES256 ID tokens',
      () async {
        final rsaPair = _generateRsaKeyPair();
        final ecPair = _generateEcKeyPair();
        final rotatedRsaPair = _generateRsaKeyPair();
        final fixedNow = DateTime.utc(2026, 6, 1, 12);
        var currentTime = fixedNow;
        var jwksFetches = 0;
        var serveRotatedKey = false;

        final pkce = OidcClient.generatePkcePair();
        final expectedChallenge = _b64Url(
          sha256.convert(ascii.encode(pkce.codeVerifier)).bytes,
        );
        expect(pkce.codeChallenge, expectedChallenge);
        expect(pkce.method, 'S256');

        final rsaJwk = <String, Object?>{
          'kty': 'RSA',
          'kid': 'rsa-1',
          'use': 'sig',
          'alg': 'RS256',
          'n': _b64Url(_bigIntToMinimalBytes(rsaPair.publicKey.modulus!)),
          'e': _b64Url(_bigIntToMinimalBytes(rsaPair.publicKey.exponent!)),
        };
        final encOnlyJwk = <String, Object?>{
          'kty': 'RSA',
          'kid': 'rsa-enc',
          'use': 'enc',
          'alg': 'RS256',
          'n': _b64Url(_bigIntToMinimalBytes(rsaPair.publicKey.modulus!)),
          'e': _b64Url(_bigIntToMinimalBytes(rsaPair.publicKey.exponent!)),
        };
        final rotatedJwk = <String, Object?>{
          'kty': 'RSA',
          'kid': 'rsa-2',
          'use': 'sig',
          'alg': 'RS256',
          'n': _b64Url(
            _bigIntToMinimalBytes(rotatedRsaPair.publicKey.modulus!),
          ),
          'e': _b64Url(
            _bigIntToMinimalBytes(rotatedRsaPair.publicKey.exponent!),
          ),
        };
        final q = ecPair.publicKey.Q!;
        final ecJwk = <String, Object?>{
          'kty': 'EC',
          'kid': 'ec-1',
          'use': 'sig',
          'crv': 'P-256',
          'alg': 'ES256',
          'x': _b64Url(_bigIntToFixedBytes(q.x!.toBigInteger()!, 32)),
          'y': _b64Url(_bigIntToFixedBytes(q.y!.toBigInteger()!, 32)),
        };

        final client = OidcClient(
          issuerUrl: 'https://auth.example.com',
          clientId: 'uniseerr-app',
          clientSecret: 'client-secret-value',
          clock: () => currentTime,
          httpClient: MockClient((request) async {
            if (request.url.path == '/.well-known/openid-configuration') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'issuer': 'https://auth.example.com',
                  'authorization_endpoint':
                      'https://auth.example.com/authorize',
                  'token_endpoint': 'https://auth.example.com/token',
                  'jwks_uri': 'https://auth.example.com/jwks',
                  'code_challenge_methods_supported': <String>['S256'],
                }),
                200,
              );
            }
            if (request.url.path == '/jwks') {
              jwksFetches += 1;
              return http.Response(
                jsonEncode(<String, Object?>{
                  'keys': serveRotatedKey
                      ? <Map<String, Object?>>[rotatedJwk, ecJwk]
                      : <Map<String, Object?>>[rsaJwk, encOnlyJwk, ecJwk],
                }),
                200,
              );
            }
            if (request.url.path == '/token') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'access_token': 'acc-tok',
                  'id_token': 'id-tok',
                  'token_type': 'Bearer',
                }),
                200,
              );
            }
            return http.Response('not found', 404);
          }),
        );

        final authUrl = await client.buildAuthorizationUrl(
          redirectUri: 'https://uniseerr.example.com/api/v1/auth/oidc/callback',
          scopes: 'openid profile email',
          state: 'state-1',
          nonce: 'nonce-1',
          codeChallenge: pkce.codeChallenge,
        );
        expect(authUrl.queryParameters['code_challenge_method'], 'S256');

        final exp = (fixedNow.millisecondsSinceEpoch ~/ 1000) + 600;
        final validRs256 = _signRs256Jwt(
          header: const <String, Object?>{'alg': 'RS256', 'kid': 'rsa-1'},
          payload: <String, Object?>{
            'iss': 'https://auth.example.com',
            'aud': 'uniseerr-app',
            'sub': 'user-123',
            'preferred_username': 'alice',
            'email': 'alice@example.com',
            'name': 'Alice',
            'groups': <String>['media', 'admins'],
            'nonce': 'nonce-1',
            'exp': exp,
          },
          privateKey: rsaPair.privateKey,
        );
        final claims = await client.verifyIdToken(
          idToken: validRs256,
          expectedNonce: 'nonce-1',
        );
        expect(claims.subject, 'user-123');
        expect(claims.username, 'alice');
        expect(claims.groups, const <String>['media', 'admins']);

        // Tampered payload rejected.
        final parts = validRs256.split('.');
        final tamperedPayload = _b64Url(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'iss': 'https://auth.example.com',
              'aud': 'uniseerr-app',
              'sub': 'admin-evil',
              'nonce': 'nonce-1',
              'exp': exp,
            }),
          ),
        );
        await expectLater(
          client.verifyIdToken(
            idToken: '${parts[0]}.$tamperedPayload.${parts[2]}',
            expectedNonce: 'nonce-1',
          ),
          throwsA(isA<UnauthorizedError>()),
        );

        // Encryption-only key (use: enc) must not verify signatures.
        final encKeyToken = _signRs256Jwt(
          header: const <String, Object?>{'alg': 'RS256', 'kid': 'rsa-enc'},
          payload: <String, Object?>{
            'iss': 'https://auth.example.com',
            'aud': 'uniseerr-app',
            'sub': 'user-123',
            'nonce': 'nonce-1',
            'exp': exp,
          },
          privateKey: rsaPair.privateKey,
        );
        await expectLater(
          client.verifyIdToken(idToken: encKeyToken, expectedNonce: 'nonce-1'),
          throwsA(isA<UnauthorizedError>()),
        );

        // Refresh cooldown blocks immediate JWKS re-fetch on unknown kid.
        serveRotatedKey = true;
        final rotatedToken = _signRs256Jwt(
          header: const <String, Object?>{'alg': 'RS256', 'kid': 'rsa-2'},
          payload: <String, Object?>{
            'iss': 'https://auth.example.com',
            'aud': 'uniseerr-app',
            'sub': 'user-rotated',
            'nonce': 'nonce-2',
            'exp': exp,
          },
          privateKey: rotatedRsaPair.privateKey,
        );
        await expectLater(
          client.verifyIdToken(idToken: rotatedToken, expectedNonce: 'nonce-2'),
          throwsA(isA<UnauthorizedError>()),
        );
        expect(jwksFetches, 1);

        // After 60s cooldown, unknown kid triggers JWKS refresh and succeeds.
        currentTime = fixedNow.add(const Duration(seconds: 61));
        final rotatedClaims = await client.verifyIdToken(
          idToken: rotatedToken,
          expectedNonce: 'nonce-2',
        );
        expect(rotatedClaims.subject, 'user-rotated');
        expect(jwksFetches, 2);

        // Real ES256 verification succeeds and wrong nonce fails.
        final validEs256 = _signEs256Jwt(
          header: const <String, Object?>{'alg': 'ES256', 'kid': 'ec-1'},
          payload: <String, Object?>{
            'iss': 'https://auth.example.com',
            'aud': 'uniseerr-app',
            'sub': 'ec-user',
            'nonce': 'ec-nonce',
            'exp': exp,
          },
          privateKey: ecPair.privateKey,
        );
        final ecClaims = await client.verifyIdToken(
          idToken: validEs256,
          expectedNonce: 'ec-nonce',
        );
        expect(ecClaims.subject, 'ec-user');
        await expectLater(
          client.verifyIdToken(
            idToken: validEs256,
            expectedNonce: 'wrong-nonce',
          ),
          throwsA(isA<UnauthorizedError>()),
        );

        // alg: none rejected.
        final noneJwt =
            '${_b64Url(utf8.encode('{"alg":"none"}'))}.${parts[1]}.sig';
        await expectLater(
          client.verifyIdToken(idToken: noneJwt, expectedNonce: 'nonce-1'),
          throwsA(isA<UnauthorizedError>()),
        );
      },
    );

    test('uses RFC 6749 client_secret_basic when supported or omitted and falls back to post when required', () async {
      Future<http.Request> performExchange({
        required String clientId,
        required String clientSecret,
        List<String>? authMethods,
      }) async {
        late http.Request capturedTokenRequest;
        final client = OidcClient(
          issuerUrl: 'https://auth.example.com',
          clientId: clientId,
          clientSecret: clientSecret,
          httpClient: MockClient((request) async {
            if (request.url.path == '/.well-known/openid-configuration') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'issuer': 'https://auth.example.com',
                  'authorization_endpoint':
                      'https://auth.example.com/authorize',
                  'token_endpoint': 'https://auth.example.com/token',
                  'jwks_uri': 'https://auth.example.com/jwks',
                  'token_endpoint_auth_methods_supported': ?authMethods,
                }),
                200,
              );
            }
            if (request.url.path == '/token') {
              capturedTokenRequest = request;
              return http.Response(
                jsonEncode(<String, Object?>{
                  'access_token': 'acc-tok',
                  'id_token': 'id-tok',
                  'token_type': 'Bearer',
                }),
                200,
              );
            }
            return http.Response('not found', 404);
          }),
        );
        await client.exchangeCodeForTokens(
          code: 'auth-code',
          redirectUri: 'https://uniseerr.example.com/callback',
          codeVerifier: 'verifier',
        );
        return capturedTokenRequest;
      }

      // Omitted token_endpoint_auth_methods_supported defaults to client_secret_basic.
      final basicRequest = await performExchange(
        clientId: 'client+id:1',
        clientSecret: 'sec:ret / value',
      );
      final expectedBasic = base64Encode(
        ascii.encode(
          '${Uri.encodeQueryComponent('client+id:1')}:'
          '${Uri.encodeQueryComponent('sec:ret / value')}',
        ),
      );
      expect(basicRequest.headers['authorization'], 'Basic $expectedBasic');
      expect(basicRequest.bodyFields.containsKey('client_id'), isFalse);
      expect(basicRequest.bodyFields.containsKey('client_secret'), isFalse);

      // Explicit list including client_secret_basic still prefers Basic auth.
      final preferredBasic = await performExchange(
        clientId: 'uniseerr',
        clientSecret: 'secret',
        authMethods: const <String>[
          'client_secret_post',
          'client_secret_basic',
        ],
      );
      expect(
        preferredBasic.headers['authorization'],
        'Basic ${base64Encode(ascii.encode('uniseerr:secret'))}',
      );

      // Explicit client_secret_post-only uses form body without Basic header.
      final postRequest = await performExchange(
        clientId: 'uniseerr',
        clientSecret: 'secret',
        authMethods: const <String>['client_secret_post'],
      );
      expect(postRequest.headers.containsKey('authorization'), isFalse);
      expect(postRequest.bodyFields['client_id'], 'uniseerr');
      expect(postRequest.bodyFields['client_secret'], 'secret');

      // Non-ASCII secret falls back to client_secret_post when allowed.
      final nonAsciiPost = await performExchange(
        clientId: 'uniseerr',
        clientSecret: 'sëcret',
      );
      expect(nonAsciiPost.headers.containsKey('authorization'), isFalse);
      expect(nonAsciiPost.bodyFields['client_secret'], 'sëcret');

      // Non-ASCII secret with client_secret_basic-only fails closed.
      await expectLater(
        performExchange(
          clientId: 'uniseerr',
          clientSecret: 'sëcret',
          authMethods: const <String>['client_secret_basic'],
        ),
        throwsA(isA<UpstreamError>()),
      );
    });

    test('validates optional at_hash against accessToken and rejects invalid iat claims', () async {
      final rsaPair = _generateRsaKeyPair();
      final fixedNow = DateTime.utc(2026, 6, 1, 12);
      final nowSeconds = fixedNow.millisecondsSinceEpoch ~/ 1000;
      final rsaJwk = <String, Object?>{
        'kty': 'RSA',
        'kid': 'rsa-1',
        'use': 'sig',
        'alg': 'RS256',
        'n': _b64Url(_bigIntToMinimalBytes(rsaPair.publicKey.modulus!)),
        'e': _b64Url(_bigIntToMinimalBytes(rsaPair.publicKey.exponent!)),
      };

      final client = OidcClient(
        issuerUrl: 'https://auth.example.com',
        clientId: 'uniseerr-app',
        clock: () => fixedNow,
        httpClient: MockClient((request) async {
          if (request.url.path == '/.well-known/openid-configuration') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'issuer': 'https://auth.example.com',
                'authorization_endpoint': 'https://auth.example.com/authorize',
                'token_endpoint': 'https://auth.example.com/token',
                'jwks_uri': 'https://auth.example.com/jwks',
              }),
              200,
            );
          }
          if (request.url.path == '/jwks') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'keys': <Map<String, Object?>>[rsaJwk],
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );

      const accessToken = 'sample-access-token-value';
      final accessTokenDigest = sha256.convert(ascii.encode(accessToken)).bytes;
      final expectedAtHash = _b64Url(
        accessTokenDigest.sublist(0, accessTokenDigest.length ~/ 2),
      );

      String buildToken(Map<String, Object?> extra) => _signRs256Jwt(
        header: const <String, Object?>{'alg': 'RS256', 'kid': 'rsa-1'},
        payload: <String, Object?>{
          'iss': 'https://auth.example.com',
          'aud': 'uniseerr-app',
          'sub': 'user-123',
          'nonce': 'nonce-1',
          'exp': nowSeconds + 600,
          ...extra,
        },
        privateKey: rsaPair.privateKey,
      );

      // Matching at_hash and valid iat succeed.
      final validToken = buildToken(<String, Object?>{
        'iat': nowSeconds - 5,
        'at_hash': expectedAtHash,
      });
      final claims = await client.verifyIdToken(
        idToken: validToken,
        expectedNonce: 'nonce-1',
        accessToken: accessToken,
      );
      expect(claims.subject, 'user-123');

      // Omitting accessToken does not fail on at_hash.
      expect(
        (await client.verifyIdToken(
          idToken: validToken,
          expectedNonce: 'nonce-1',
        )).subject,
        'user-123',
      );

      // Mismatched accessToken rejected.
      await expectLater(
        client.verifyIdToken(
          idToken: validToken,
          expectedNonce: 'nonce-1',
          accessToken: 'wrong-access-token',
        ),
        throwsA(isA<UnauthorizedError>()),
      );

      // Non-ASCII accessToken rejected when at_hash is present.
      await expectLater(
        client.verifyIdToken(
          idToken: validToken,
          expectedNonce: 'nonce-1',
          accessToken: 'töken',
        ),
        throwsA(isA<UnauthorizedError>()),
      );

      // Non-string at_hash rejected.
      final nonStringAtHash = buildToken(<String, Object?>{'at_hash': 12345});
      await expectLater(
        client.verifyIdToken(
          idToken: nonStringAtHash,
          expectedNonce: 'nonce-1',
          accessToken: accessToken,
        ),
        throwsA(isA<UnauthorizedError>()),
      );

      // Future iat beyond clockSkew (30s) rejected.
      final futureIat = buildToken(<String, Object?>{'iat': nowSeconds + 60});
      await expectLater(
        client.verifyIdToken(idToken: futureIat, expectedNonce: 'nonce-1'),
        throwsA(isA<UnauthorizedError>()),
      );

      // Non-numeric and explicit null iat claims rejected.
      final stringIat = buildToken(<String, Object?>{'iat': 'invalid'});
      await expectLater(
        client.verifyIdToken(idToken: stringIat, expectedNonce: 'nonce-1'),
        throwsA(isA<UnauthorizedError>()),
      );
      final nullIat = buildToken(<String, Object?>{'iat': null});
      await expectLater(
        client.verifyIdToken(idToken: nullIat, expectedNonce: 'nonce-1'),
        throwsA(isA<UnauthorizedError>()),
      );
    });
  });

  group('NotificationClient', () {
    test(
      'strictly separates SFW and adult webhook channels without fallback',
      () async {
        final calls = <(Uri, Map<String, Object?>)>[];
        final client = NotificationClient(
          sfwWebhookUrl: 'https://discord.com/api/webhooks/111/sfw-token',
          adultWebhookUrl: null,
          httpClient: MockClient((request) async {
            calls.add((
              request.url,
              jsonDecode(request.body) as Map<String, Object?>,
            ));
            return http.Response('', 204);
          }),
        );

        final sfwResult = await client.send(
          const NotificationEvent(
            eventType: 'request.created',
            title: 'New Movie',
            message: 'Requested Example',
            isAdult: false,
            mediaType: MediaType.movie,
          ),
        );
        expect(sfwResult.delivered, isTrue);
        expect(sfwResult.channel, 'sfw');
        expect(calls, hasLength(1));
        expect(calls.single.$2.containsKey('embeds'), isTrue);

        // Adult event must NOT fall back to SFW webhook URL.
        final adultResult = await client.send(
          const NotificationEvent(
            eventType: 'request.created',
            title: 'Adult Work',
            message: 'Requested Adult Work',
            isAdult: true,
          ),
        );
        expect(adultResult.delivered, isFalse);
        expect(adultResult.channel, 'adult');
        expect(calls, hasLength(1));
      },
    );

    test(
      'blocks non-public webhook URLs and sends generic JSON payloads',
      () async {
        final internalClient = NotificationClient(
          sfwWebhookUrl: 'http://127.0.0.1:9000/hook',
          httpClient: MockClient((_) async => http.Response('ok', 200)),
        );
        await expectLater(
          internalClient.send(
            const NotificationEvent(
              eventType: 'test',
              title: 'Test',
              message: 'Msg',
              isAdult: false,
            ),
          ),
          throwsA(isA<ForbiddenError>()),
        );

        Map<String, Object?>? captured;
        final genericClient = NotificationClient(
          adultWebhookUrl: 'https://hooks.example.com/adult-hook',
          httpClient: MockClient((request) async {
            captured = jsonDecode(request.body) as Map<String, Object?>;
            return http.Response('ok', 200);
          }),
        );
        final result = await genericClient.send(
          const NotificationEvent(
            eventType: 'request.available',
            title: 'Available',
            message: 'Ready',
            isAdult: true,
            mediaType: MediaType.manga,
          ),
        );
        expect(result.delivered, isTrue);
        expect(captured?['event'], 'request.available');
        expect(captured?['isAdult'], isTrue);
        expect(captured?['mediaType'], 'manga');
      },
    );

    test('signs outbound webhook payloads with HMAC-SHA256 when webhookSecret is configured', () async {
      final fixedTime = DateTime.utc(2026, 12, 23, 22, 0);
      const secret = 'outbound-signing-secret';
      final capturedRequests = <http.Request>[];
      final signedClient = NotificationClient(
        sfwWebhookUrl: 'https://hooks.example.com/signed-hook',
        webhookSecret: secret,
        clock: () => fixedTime,
        httpClient: MockClient((request) async {
          capturedRequests.add(request);
          return http.Response('ok', 200);
        }),
      );
      await signedClient.send(
        const NotificationEvent(
          eventType: 'request_approved',
          title: 'Approved',
          message: 'Ready to download',
          isAdult: false,
          mediaType: MediaType.movie,
        ),
      );
      expect(capturedRequests, hasLength(1));
      final signedRequest = capturedRequests.single;
      final signature = signedRequest.headers['x-uniseerr-signature'];
      final timestamp = signedRequest.headers['x-uniseerr-timestamp'];
      expect(timestamp, '${fixedTime.millisecondsSinceEpoch ~/ 1000}');
      expect(signature, isNotNull);
      expect(
        HmacWebhookSigner.verify(
          secret: secret,
          signatureHeader: signature,
          timestampHeader: timestamp,
          body: signedRequest.bodyBytes,
          clock: () => fixedTime,
        ),
        isTrue,
      );

      final unsignedClient = NotificationClient(
        sfwWebhookUrl: 'https://hooks.example.com/unsigned-hook',
        webhookSecret: '   ',
        clock: () => fixedTime,
        httpClient: MockClient((request) async {
          capturedRequests.add(request);
          return http.Response('ok', 200);
        }),
      );
      await unsignedClient.send(
        const NotificationEvent(
          eventType: 'request_approved',
          title: 'Approved',
          message: 'Ready to download',
          isAdult: false,
        ),
      );
      expect(capturedRequests, hasLength(2));
      expect(
        capturedRequests.last.headers.containsKey('x-uniseerr-signature'),
        isFalse,
      );
      expect(
        capturedRequests.last.headers.containsKey('x-uniseerr-timestamp'),
        isFalse,
      );
    });
  });

  group('OidcClient issuer error mapping', () {
    test(
      'throws typed DomainError instead of ArgumentError for invalid issuers',
      () async {
        expect(
          () =>
              OidcClient(issuerUrl: 'http://issuer.example.com', clientId: 'c'),
          throwsA(isA<ValidationError>()),
        );
        expect(
          () =>
              OidcClient(issuerUrl: 'https://issuer.example.com', clientId: ''),
          throwsA(isA<ValidationError>()),
        );

        final badDiscoveryClient = OidcClient(
          issuerUrl: 'https://issuer.example.com',
          clientId: 'client-1',
          httpClient: MockClient((request) async {
            return http.Response(
              jsonEncode(<String, Object?>{
                'issuer': 'http://malformed.local',
                'authorization_endpoint': 'https://issuer.example.com/auth',
                'token_endpoint': 'https://issuer.example.com/token',
                'jwks_uri': 'https://issuer.example.com/jwks',
              }),
              200,
            );
          }),
        );
        await expectLater(
          badDiscoveryClient.discover,
          throwsA(isA<UpstreamError>()),
        );

        final ecPair = _generateEcKeyPair();
        final point = ecPair.publicKey.Q!;
        final now = DateTime.utc(2026, 5, 1, 12);
        final header = _b64Url(
          utf8.encode(
            jsonEncode(<String, Object?>{'alg': 'ES256', 'kid': 'k1'}),
          ),
        );
        final payload = _b64Url(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'iss': 'http://bad-issuer.local',
              'aud': 'client-1',
              'sub': 'u1',
              'nonce': 'n1',
              'exp': (now.millisecondsSinceEpoch ~/ 1000) + 300,
              'iat': now.millisecondsSinceEpoch ~/ 1000,
            }),
          ),
        );
        final signingInput = Uint8List.fromList(
          ascii.encode('$header.$payload'),
        );
        final signer = ECDSASigner(SHA256Digest())
          ..init(
            true,
            ParametersWithRandom(
              PrivateKeyParameter<ECPrivateKey>(ecPair.privateKey),
              _deterministicRandom(),
            ),
          );
        final sig = signer.generateSignature(signingInput) as ECSignature;
        final rawSig = Uint8List(64)
          ..setRange(0, 32, _bigIntToFixedBytes(sig.r, 32))
          ..setRange(32, 64, _bigIntToFixedBytes(sig.s, 32));
        final token = '$header.$payload.${_b64Url(rawSig)}';

        final badClaimClient = OidcClient(
          issuerUrl: 'https://issuer.example.com',
          clientId: 'client-1',
          clock: () => now,
          httpClient: MockClient((request) async {
            if (request.url.path.endsWith(
              '/.well-known/openid-configuration',
            )) {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'issuer': 'https://issuer.example.com',
                  'authorization_endpoint': 'https://issuer.example.com/auth',
                  'token_endpoint': 'https://issuer.example.com/token',
                  'jwks_uri': 'https://issuer.example.com/jwks',
                }),
                200,
              );
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'keys': <Map<String, Object?>>[
                  <String, Object?>{
                    'kty': 'EC',
                    'crv': 'P-256',
                    'use': 'sig',
                    'alg': 'ES256',
                    'kid': 'k1',
                    'x': _b64Url(
                      _bigIntToFixedBytes(point.x!.toBigInteger()!, 32),
                    ),
                    'y': _b64Url(
                      _bigIntToFixedBytes(point.y!.toBigInteger()!, 32),
                    ),
                  },
                ],
              }),
              200,
            );
          }),
        );
        await expectLater(
          () =>
              badClaimClient.verifyIdToken(idToken: token, expectedNonce: 'n1'),
          throwsA(isA<UnauthorizedError>()),
        );
      },
    );
  });
}
