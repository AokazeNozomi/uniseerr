import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

const _syntheticLibraryAdapter = r'''
import asyncio
from pathlib import Path
from provider_errors import ProviderError

PLAY_HOST = "play.example.org"
HOST = "www.example.org"

async def account(operation, data, private, permit):
    cookies = private.get("cookies", [])
    value = cookies[0]["value"] if cookies else ""
    if value == "expired":
        raise ProviderError("unauthorized")
    if operation == "verifySession":
        return {"verified": True}, None
    if operation == "purchases":
        await asyncio.sleep(0)
        title = "Alpha" if value == "first" else "Beta"
        return {
            "items": [
                {
                    "externalId": "RJ123456",
                    "title": title,
                    "mediaType": "audio",
                    "isAdult": False,
                }
            ]
        }, None
    raise ProviderError("unavailable")
''';

const _syntheticOriginalsAdapter = r'''
from pathlib import Path
from provider_errors import ProviderError

async def originals(operation, data, private, permit, account, media):
    if operation == "verifySession":
        return {"verified": True}
    if operation != "download":
        raise ProviderError("unavailable")
    root = Path(private["directory"])
    sizes = {}
    for name, payload in [
        ("original_001.rar", b"Rar!\x1a\x07\x00" + b"a" * 9),
        ("original_002.7z", b"7z\xbc\xaf\x27\x1c\x00\x04" + b"b" * 8),
        ("original_003.zip", b"PK\x03\x04\x00\x00\x00\x00" + b"c" * 8),
    ]:
        selected = (await permit(names=[name]))["selected"]
        if name in selected:
            (root / name).write_bytes(payload)
            sizes[name] = len(payload)
    if not sizes:
        raise ProviderError("invalid")
    return {"sizes": sizes}
''';

void main() {
  test('live retail catalog uses pinned native connections', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final session = ProviderSession(
      cookiesDirectory: root,
      secretRedactor: SecretRedactor(),
    );
    final id = (await ProviderExtension.stores()).keys.single;
    final provider = await ProviderExtension.load(id);
    expect(provider.isPython, isTrue);
    final fixture = jsonDecode(
      await File('test/fixtures/live_products.json').readAsString(),
    ) as Map;
    await Future.wait(
      fixture.entries.map((entry) async {
        final rows = await session.items(
          1,
          id,
          'search',
          query: entry.key as String,
        );
        expect(rows.single['externalId'], entry.key);
        expect(rows.single['contentRating'], entry.value);
      }),
    );
  }, skip: Platform.environment['LIVE_PROVIDER_TESTS'] != '1');

  test('library adapter isolates overlapping purchases, propagates auth errors, and supports subset download selection', () async {
    final realDir = await ProviderExtension.directory();
    final tempProviderDir = await Directory.systemTemp.createTemp(
      'py_provider_test_',
    );
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() async {
      ProviderExtension.setDirectoryOverride(null);
      await tempProviderDir.delete(recursive: true);
      await root.delete(recursive: true);
    });

    for (final file in ['worker.py', 'provider_errors.py']) {
      await File.fromUri(realDir.uri.resolve(file))
          .copy(tempProviderDir.uri.resolve(file).toFilePath());
    }
    await File.fromUri(tempProviderDir.uri.resolve('retail.provider.json'))
        .writeAsString(
          jsonEncode({
            'apps': ['inkarr'],
            'name': 'Synthetic',
            'runtime': 'python',
            'transport': 'library',
            'cookieDomain': 'play.example.org',
            'downloadDomain': 'www.example.org',
            'downloadProtocol': 'originals-v1',
            'downloadMedia': 'audio',
            'receiveSession': true,
            'sessionProtocol': 'verified-v1',
            'hosts': ['play.example.org', 'www.example.org'],
            'capabilities': ['verifySession', 'purchases', 'download'],
          }),
        );
    await File.fromUri(tempProviderDir.uri.resolve('retail.py'))
        .writeAsString(_syntheticLibraryAdapter);
    final downloadsDir = await Directory.fromUri(
      tempProviderDir.uri.resolve('downloads/'),
    ).create();
    await File.fromUri(downloadsDir.uri.resolve('retail.py'))
        .writeAsString(_syntheticOriginalsAdapter);
    ProviderExtension.setDirectoryOverride(tempProviderDir);

    final client = PublicHttpClient(
      httpsOnly: true,
      dnsLookup: (_) async => [InternetAddress('93.184.216.34')],
    );
    addTearDown(client.close);
    final session = ProviderSession(
      cookiesDirectory: root,
      secretRedactor: SecretRedactor(),
      httpClient: client,
    );

    for (final entry in {1: 'first', 2: 'second', 3: 'expired'}.entries) {
      final status = await session.invoke(
        entry.key,
        'retail',
        'sessionStatus',
        {},
      );
      await session.save(
        entry.key,
        'retail',
        jsonEncode({
          'sessionProtocol': 'originals-v1',
          'revision': status['revision'],
          'cookies': [
            {
              'name': 'sid',
              'value': entry.value,
              'domain': 'play.example.org',
              'path': '/',
              'secure': true,
              'httpOnly': true,
            },
            {
              'name': 'store',
              'value': entry.value,
              'domain': 'www.example.org',
              'path': '/',
              'secure': true,
              'httpOnly': true,
            },
          ],
        }),
      );
    }

    await expectLater(
      session.items(3, 'retail', 'purchases'),
      throwsA(isA<UnauthorizedError>()),
    );
    final rows = await Future.wait([
      for (final user in [1, 2]) session.items(user, 'retail', 'purchases'),
    ]);
    expect(rows.map((r) => r.single['title']), ['Alpha', 'Beta']);
    expect(rows.first.single['mediaType'], 'audio');

    final staging = Directory.fromUri(root.uri.resolve('staging/'));
    await staging.create();
    final files = await session.download(
      1,
      'retail',
      'RJ123456',
      staging,
      selectPaths: (paths) => paths.where((p) => !p.endsWith('.zip')),
    );
    expect(files.map((f) => f.uri.pathSegments.last).toList(), [
      'original_001.rar',
      'original_002.7z',
    ]);
    expect(files.every((f) => f.existsSync()), isTrue);
  });
}
