import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

void main() {
  final fixture = (jsonDecode(
    File('test/fixtures/retail.json').readAsStringSync(),
  ) as Map).cast<String, String>();
  final work = fixture['id']!;

  test(
    'provider scripts isolate public requests, per-user sessions and purchases',
    () async {
      final directory = await Directory.systemTemp.createTemp();
      addTearDown(() => directory.delete(recursive: true));
      final entries = await ProviderExtension.stores();
      final id = fixture['provider']!;
      expect(entries, contains(id));
      final session = ProviderSession(
        cookiesDirectory: directory,
        secretRedactor: SecretRedactor(),
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith(fixture['catalogPath']!)) {
            expect(request.headers.containsKey('cookie'), isFalse);
            return http.Response(fixture['catalog']!, 200);
          }
          expect(request.headers['cookie'], 'sid=private');
          if (request.url.path.endsWith(fixture['salesPath']!)) {
            return http.Response(fixture['sales']!, 200);
          }
          return http.Response(fixture['works']!, 200);
        }),
      );
      expect(
        (await session.items(
          0,
          id,
          'search',
          query: work.toLowerCase(),
        )).single['title'],
        'Example',
      );
      await session.save(1, id, 'sid=private');
      expect(
        (await session.items(1, id, 'purchases')).single['mediaType'],
        'audio',
      );
      await expectLater(
        session.items(2, id, 'purchases'),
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
      final id = fixture['provider']!;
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
      await session.save(1, id, 'sid=private');
      final directory = Directory.fromUri(root.uri.resolve('files/'));
      final files = await session.download(1, id, work, directory);
      expect(await files.single.readAsString(), 'binary');
      await expectLater(
        session.download(1, id, work, directory),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test(
    'signed downloads isolate origin cookies and reject traversal',
    () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final id = fixture['provider']!;
      var path = 'folder/song.wav';
      final session = ProviderSession(
        cookiesDirectory: root,
        secretRedactor: SecretRedactor(),
        httpClient: MockClient((request) async {
          if (request.url.host == 'files.cloudfront.net') {
            expect(request.headers['cookie'], 'grant=limited');
            if (request.url.path.endsWith('.json')) {
              return http.Response('{"$path":{"hashname":"content"}}', 200);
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
      await session.save(1, id, 'sid=private');
      final directory = Directory.fromUri(root.uri.resolve('files/'));
      final files = await session.download(1, id, work, directory);
      expect(await files.single.readAsString(), 'data');
      path = '../escaped';
      await expectLater(
        session.download(1, id, work, directory),
        throwsA(isA<UpstreamError>()),
      );
      expect(await File.fromUri(root.uri.resolve('escaped')).exists(), isFalse);
    },
  );
}
