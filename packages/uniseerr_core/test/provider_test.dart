import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

const _exampleJs = r'''
// @ts-check
function* provider(operation, input) {
  if (operation === 'manifest') {
    return {
      apps: ['uniseerr', 'inkarr', 'phonarr'],
      name: 'Example',
      cookieDomain: 'example.test',
      loginOrigin: 'https://login.example.test',
      hosts: ['example.test', 'files.cloudfront.net'],
      covers: ['img.example.test'],
      media: ['manga', 'audio'],
      capabilities: ['identify', 'browse', 'search', 'detail', 'purchases', 'login', 'download'],
    };
  }
  if (operation === 'identify') {
    const match = /\b[RBV]J\d{6,8}\b/.exec(String(input.name || '').toUpperCase());
    return { externalId: match ? match[0] : null };
  }
  if (operation === 'search' || operation === 'browse' || operation === 'detail') {
    const code = String(input.externalId || input.query || '').trim().toUpperCase();
    const res = yield { url: 'https://example.test/api/product.json?workno=' + code };
    const rows = JSON.parse(res.body);
    return {
      items: rows.map((row) => ({
        externalId: row.product_id,
        title: row.work_name,
        contentRating: row.age_category === 1 ? 'safe' : 'adult',
        canonicalUrl: 'https://example.test/work/' + row.product_id,
      })),
    };
  }
  if (operation === 'purchases') {
    const res = yield { url: 'https://example.test/api/sales' };
    const rows = JSON.parse(res.body);
    return {
      items: rows.map((row) => ({
        externalId: row.workno,
        title: 'Example',
        mediaType: 'audio',
        isAdult: false,
      })),
    };
  }
  if (operation === 'login') {
    if (input.challenge) {
      const challenge = input.challenge;
      const res = yield {
        url: challenge.url,
        form: challenge.form,
        referer: challenge.url,
        secrets: { code: challenge.field },
      };
      if (res.status !== 200 && res.status !== 302) {
        return { verified: false };
      }
      const count = yield { url: 'https://example.test/api/count' };
      return { verified: count.status === 200 };
    }
    const start = yield { url: 'https://login.example.test/login?user=self' };
    const tokenMatch = /name="_token"[^>]*value="([^"]+)"/.exec(start.body);
    const page = yield {
      url: 'https://login.example.test/login',
      form: { _token: tokenMatch ? tokenMatch[1] : '' },
      referer: 'https://login.example.test/login',
      secrets: { username: 'login_id', password: 'password' },
    };
    const codeMatch = /autocomplete="one-time-code"/.exec(page.body);
    if (codeMatch) {
      const actionMatch = /action="([^"]+)"/.exec(page.body);
      const nextToken = /name="_token"[^>]*value="([^"]+)"/.exec(page.body);
      const target = actionMatch ? actionMatch[1] : '/code';
      const url = target.startsWith('http') ? target : 'https://login.example.test' + target;
      return {
        challenge: {
          url,
          form: { _token: nextToken ? nextToken[1] : '' },
          field: 'code',
        },
      };
    }
    const count = yield { url: 'https://example.test/api/count' };
    return { verified: count.status === 200 };
  }
  throw new Error('unsupported');
}
''';

const _exampleDownloadJs = r'''
// @ts-check
function* provider(operation, input) {
  if (operation !== 'download') throw new Error('unsupported');
  const code = String(input.externalId || '').trim().toUpperCase();
  const page = yield { url: 'https://example.test/download/' + code + '.html', probe: true };
  if (page.archive) {
    return { files: [{ path: code + '.zip', url: 'https://example.test/download/' + code + '.html' }] };
  }
  const token = yield {
    url: 'https://example.test/api/sign?workno=' + code,
    captureCookies: 'cookies',
    scopeField: 'url',
  };
  const base = JSON.parse(token.body).url.replace(/\/+$/, '') + '/';
  const tree = yield { url: base + 'ziptree.json' };
  const data = JSON.parse(tree.body);
  return {
    files: Object.entries(data).map(([path, entry]) => ({
      path,
      url: base + entry.hashname,
    })),
  };
}
''';

void main() {
  late Directory providerDir;

  setUp(() async {
    providerDir = await Directory.systemTemp.createTemp('js_provider_test_');
    await File.fromUri(providerDir.uri.resolve('example.js'))
        .writeAsString(_exampleJs);
    final downloadsDir = await Directory.fromUri(
      providerDir.uri.resolve('downloads/'),
    ).create();
    await File.fromUri(downloadsDir.uri.resolve('example.js'))
        .writeAsString(_exampleDownloadJs);
    ProviderExtension.setDirectoryOverride(providerDir);
  });

  tearDown(() async {
    ProviderExtension.setDirectoryOverride(null);
    if (await providerDir.exists()) {
      await providerDir.delete(recursive: true);
    }
  });

  const work = 'RJ123456';

  test('login isolates credentials, checks the code and verifies the session', () async {
    for (final scenario in ['direct', 'code', 'reject', 'unsafe']) {
      var submitted = 0;
      final login = ProviderLogin(
        'example',
        MockClient((request) async {
          if (request.method == 'POST') {
            submitted++;
            if (submitted == 1) {
              expect(request.bodyFields['password'], ' p&ss ');
              expect(request.bodyFields['_token'], 'start');
              if (scenario != 'direct') {
                final action = scenario == 'unsafe'
                    ? 'https://other.invalid/code'
                    : '/code';
                return http.Response(
                  '<form action="$action"><input type="hidden" name="_token" value="next"><input name="code" autocomplete="one-time-code"></form>',
                  200,
                  headers: {'set-cookie': 'pending=stage1; Path=/'},
                );
              }
            } else {
              expect(request.headers['cookie'], 'pending=stage1');
              expect(request.bodyFields, {'_token': 'next', 'code': '012345'});
              if (scenario == 'reject') return http.Response('', 403);
            }
            return http.Response(
              '',
              302,
              isRedirect: true,
              headers: {'location': '/done'},
            );
          }
          if (request.url.query == 'user=self') {
            return http.Response(
              '<form><input name="_token" type="hidden" value="start"><input name="password"></form>',
              200,
            );
          }
          if (request.url.path.endsWith('/count')) {
            return http.Response(
              '{"user":1}',
              200,
              headers: {'set-cookie': 'session=accepted; Path=/'},
            );
          }
          return http.Response('', 200);
        }),
      );
      var result = await login.submit({
        'username': 'example',
        'password': ' p&ss ',
      });
      if (scenario != 'direct') {
        expect(result, isNull);
        final finish = login.submit({'code': '012345'});
        if (scenario == 'unsafe' || scenario == 'reject') {
          await expectLater(finish, throwsA(anything));
          expect(submitted, scenario == 'unsafe' ? 1 : 2);
          continue;
        }
        result = await finish;
      }
      expect(result, contains('accepted'));
      expect(result, isNot(contains('stage1')));
    }
  });

  test(
    'provider scripts isolate public requests, per-user sessions and purchases',
    () async {
      final directory = await Directory.systemTemp.createTemp();
      addTearDown(() => directory.delete(recursive: true));
      final entries = await ProviderExtension.stores();
      expect(entries, contains('example'));
      final session = ProviderSession(
        cookiesDirectory: directory,
        secretRedactor: SecretRedactor(),
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('product.json')) {
            expect(request.headers.containsKey('cookie'), isFalse);
            return http.Response(
              jsonEncode([
                {'product_id': work, 'work_name': 'Example', 'age_category': 1},
              ]),
              200,
            );
          }
          expect(request.headers['cookie'], 'sid=private');
          return http.Response(
            jsonEncode([
              {'workno': work},
            ]),
            200,
          );
        }),
      );
      expect(
        (await session.items(
          0,
          'example',
          'search',
          query: work.toLowerCase(),
        )).single['title'],
        'Example',
      );
      await session.save(1, 'example', 'sid=private');
      expect(
        (await session.items(1, 'example', 'purchases')).single['mediaType'],
        'audio',
      );
      await expectLater(
        session.items(2, 'example', 'purchases'),
        throwsA(isA<UnauthorizedError>()),
      );
      await expectLater(
        ProviderExtension.load('../missing'),
        throwsA(isA<ValidationError>()),
      );
    },
  );

  test(
    'purchased archives use a private cookie and cannot overwrite files',
    () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final session = ProviderSession(
        cookiesDirectory: root,
        secretRedactor: SecretRedactor(),
        httpClient: MockClient((request) async {
          expect(request.headers['cookie'], 'sid=private');
          return http.Response(
            'binary',
            200,
            headers: {'content-type': 'application/zip'},
          );
        }),
      );
      await session.save(1, 'example', 'sid=private');
      final directory = Directory.fromUri(root.uri.resolve('files/'));
      final files = await session.download(1, 'example', work, directory);
      expect(await files.single.readAsString(), 'binary');
      await expectLater(
        session.download(1, 'example', work, directory),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test(
    'signed downloads isolate origin cookies and reject traversal',
    () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      var filePath = 'folder/song.wav';
      final session = ProviderSession(
        cookiesDirectory: root,
        secretRedactor: SecretRedactor(),
        httpClient: MockClient((request) async {
          if (request.url.host == 'files.cloudfront.net') {
            expect(request.headers['cookie'], 'grant=limited');
            if (request.url.path.endsWith('.json')) {
              return http.Response('{"$filePath":{"hashname":"content"}}', 200);
            }
            expect(request.url.path, '/work/content');
            return http.Response('data', 200);
          }
          expect(request.headers['cookie'], 'sid=private');
          if (request.url.path.endsWith('.html')) {
            return http.Response('<html></html>', 200);
          }
          return http.Response(
            '{"url":"https://files.cloudfront.net/work/","cookies":{"grant":"limited"}}',
            200,
          );
        }),
      );
      await session.save(1, 'example', 'sid=private');
      final directory = Directory.fromUri(root.uri.resolve('files/'));
      final files = await session.download(1, 'example', work, directory);
      expect(await files.single.readAsString(), 'data');
      filePath = '../escaped';
      await expectLater(
        session.download(1, 'example', work, directory),
        throwsA(isA<ForbiddenError>()),
      );
      expect(await File.fromUri(root.uri.resolve('escaped')).exists(), isFalse);
    },
  );
}
