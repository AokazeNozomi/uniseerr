import 'dart:io';

import 'package:test/test.dart';
import 'package:uniseerr_core/src/extensions/session_receiver.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

void main() {
  late Directory directory;
  late SessionReceiver first;
  late SessionReceiver second;
  const cookies = [
    ProviderCookie(
      name: 'sid',
      value: 'fixture',
      domain: 'example.org',
      httpOnly: true,
    ),
  ];
  setUp(() async {
    directory = await Directory.systemTemp.createTemp();
    first = SessionReceiver(
      ProviderCookieStore(File.fromUri(directory.uri.resolve('one.json'))),
    );
    second = SessionReceiver(
      ProviderCookieStore(File.fromUri(directory.uri.resolve('two.json'))),
    );
  });
  tearDown(() async {
    await first.revoke();
    await second.revoke();
    await directory.delete(recursive: true);
  });

  test(
    'receivers isolate tickets and reject replay after publication',
    () async {
      final revision = (await first.status())['revision'];
      await second.status();
      await expectLater(
        second.replace(revision, cookies),
        throwsA(isA<ConflictError>()),
      );
      await first.replace(revision, cookies);
      await expectLater(
        first.replace(revision, cookies),
        throwsA(isA<ConflictError>()),
      );
      expect((await first.status())['configured'], isTrue);
      expect((await second.status())['configured'], isFalse);
      expect((await first.status()).toString(), isNot(contains('fixture')));
    },
  );

  test(
    'separate ProviderSession instances do not share receiver state',
    () async {
      final providerDir = await Directory.systemTemp.createTemp();
      addTearDown(() async {
        ProviderExtension.setDirectoryOverride(null);
        await providerDir.delete(recursive: true);
      });
      await File.fromUri(providerDir.uri.resolve('example.provider.json'))
          .writeAsString(
            '{"apps":["inkarr"],"name":"Example","runtime":"python",'
            '"transport":"library","cookieDomain":"example.org",'
            '"receiveSession":true,"sessionProtocol":"verified-v1",'
            '"hosts":["example.org"],"capabilities":["verifySession"]}',
          );
      await File.fromUri(providerDir.uri.resolve('example.py'))
          .writeAsString('');
      ProviderExtension.setDirectoryOverride(providerDir);

      final sessionA = ProviderSession(
        cookiesDirectory: directory,
        secretRedactor: SecretRedactor(),
      );
      final sessionB = ProviderSession(
        cookiesDirectory: directory,
        secretRedactor: SecretRedactor(),
      );
      final statusA = await sessionA.invoke(1, 'example', 'sessionStatus', {});
      final statusB = await sessionB.invoke(1, 'example', 'sessionStatus', {});
      expect(statusA['revision'], isNot(equals(statusB['revision'])));
      final guardA = sessionA.publicationGuard(1, 'example');
      final guardB = sessionB.publicationGuard(1, 'example');
      await sessionA.invoke(1, 'example', 'revokeSession', {});
      expect(guardA, throwsA(isA<ConflictError>()));
      guardB();
    },
  );

  test(
    'publication guards are invalidated only for the affected session',
    () async {
      final providerDir = await Directory.systemTemp.createTemp();
      addTearDown(() async {
        ProviderExtension.setDirectoryOverride(null);
        await providerDir.delete(recursive: true);
      });
      await File.fromUri(providerDir.uri.resolve('example.provider.json'))
          .writeAsString(
            '{"apps":["inkarr"],"name":"Example","runtime":"python",'
            '"transport":"library","cookieDomain":"example.org",'
            '"receiveSession":true,"sessionProtocol":"verified-v1",'
            '"hosts":["example.org"],"capabilities":["verifySession"]}',
          );
      await File.fromUri(providerDir.uri.resolve('example.py'))
          .writeAsString('');
      ProviderExtension.setDirectoryOverride(providerDir);

      final sessions = ProviderSession(
        cookiesDirectory: directory,
        secretRedactor: SecretRedactor(),
      );
      final check = sessions.publicationGuard(1, 'example');
      final other = sessions.publicationGuard(2, 'example');
      check();
      await sessions.invoke(1, 'example', 'revokeSession', {});
      expect(check, throwsA(isA<ConflictError>()));
      other();
    },
  );

  test('read-only sessions reject mixed scopes and incomplete grants', () {
    final purchase = cookies.single.toJson();
    final grant = {...purchase, 'domain': 'store.example.org'};
    expect(
      () => parseScopedSession([purchase, grant], 'example.org'),
      throwsA(isA<ValidationError>()),
    );
    expect(
      () => parseScopedSession(
        [purchase],
        'example.org',
        downloadDomain: 'store.example.org',
      ),
      throwsA(isA<ValidationError>()),
    );
    expect(
      parseScopedSession(
        [purchase, grant],
        'example.org',
        downloadDomain: 'store.example.org',
      ),
      hasLength(2),
    );
    expect(
      () => parseScopedSession(
        [
          purchase,
          {...grant, 'secure': false},
        ],
        'example.org',
        downloadDomain: 'store.example.org',
      ),
      throwsA(isA<ValidationError>()),
    );
  });

  test('disconnect during atomic save invalidates late publication', () async {
    final revision = (await first.status())['revision'];
    final pending = first.replace(revision, cookies);
    await first.revoke();
    await expectLater(pending, throwsA(isA<ConflictError>()));
    expect(await first.store.load(), isEmpty);
    expect(await directory.list().toList(), isEmpty);
  });

  test('isEvictable tracks ticket expiration and idle lifetime', () async {
    final start = DateTime.now();
    expect(first.isEvictable(start), isFalse);
    expect(first.isEvictable(start.add(const Duration(minutes: 4))), isTrue);

    await first.status();
    expect(first.isEvictable(DateTime.now()), isFalse);
    expect(
      first.isEvictable(DateTime.now().add(const Duration(minutes: 4))),
      isTrue,
    );
  });
}
