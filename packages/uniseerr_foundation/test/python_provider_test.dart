import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

void main() {
  test('bundled adapter keeps overlapping purchases isolated and propagates auth errors', () async {
    if (Platform.environment['PROVIDER_PYTHON'] == null) {
      markTestSkipped('Requires the optional Python provider runtime');
      return;
    }
    final id = (await ProviderExtension.stores()).keys.single;
    final responses = jsonDecode(
      await File('test/fixtures/python_library.json').readAsString(),
    ) as Map<String, Object?>;
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final simulated = ProviderSession(
      cookiesDirectory: root,
      secretRedactor: SecretRedactor(),
      httpClient: MockClient((req) async {
        final op = req.url.pathSegments.last;
        final cookie = req.headers['cookie'];
        if (cookie == 'sid=expired') return http.Response('', 401);
        final name = cookie == 'sid=first' ? 'Alpha' : 'Beta';
        return http.Response(
          jsonEncode(responses[op]!).replaceAll('USER_TITLE', name),
          200,
        );
      }),
    );
    await simulated.save(1, id, 'sid=first');
    await simulated.save(2, id, 'sid=second');
    await simulated.save(3, id, 'sid=expired');
    await expectLater(
      simulated.items(3, id, 'purchases'),
      throwsA(isA<UnauthorizedError>()),
    );
    final rows = await Future.wait([
      for (final user in [1, 2]) simulated.items(user, id, 'purchases'),
    ]);
    expect(rows.map((r) => r.single['title']), ['Alpha', 'Beta']);
    expect(rows.first.single['mediaType'], 'audio');
  });
}
