import 'dart:convert';
import 'dart:io';

import 'package:uniseerr_foundation/uniseerr_foundation.dart';

Future<void> main() async {
  final store = (await ProviderExtension.stores()).entries.single;
  final id = store.key;
  final root = await ProviderExtension.directory();
  final session = ProviderSession(
    cookiesDirectory: root,
    secretRedactor: SecretRedactor(),
  );
  final portal = Platform.environment['TEST_APP'] == 'uniseerr';
  if ((store.value['loginOrigin'] != null) != portal ||
      (store.value['localSession'] == true) != portal ||
      (store.value['receiveSession'] == true) == portal ||
      !(store.value['capabilities'] as List).contains('purchases') ||
      !(store.value['capabilities'] as List).contains('verifySession') ||
      store.value['downloadProtocol'] != 'originals-v1' ||
      (store.value['capabilities'] as List).contains('download') == portal ||
      await File.fromUri(root.uri.resolve('downloads/$id.py')).exists() ==
          portal) {
    throw StateError('Unexpected private operation');
  }
  for (final action in <Future<Object> Function()>[
    if (portal) () => session.save(1, id, 'sid=test'),
    () => session.download(1, id, 'value', root),
  ]) {
    try {
      await action();
      throw StateError('Unavailable action succeeded');
    } on DomainError catch (error) {
      if (error is! ServiceUnavailableError &&
          error is! ForbiddenError &&
          error is! UnauthorizedError) {
        rethrow;
      }
      continue;
    }
  }
  if (!portal) {
    final status = await session.invoke(1, id, 'sessionStatus', {});
    if (status['sessionProtocol'] != 'verified-v1' ||
        status['revision'] is! String) {
      throw StateError('Missing receiver negotiation');
    }
    try {
      await session.save(1, id, 'sid=test');
      throw StateError('Unverified import succeeded');
    } on ValidationError {
      // Only a scoped envelope is accepted.
    }
    await session.invoke(1, id, 'revokeSession', {});
    try {
      await session.save(
        1,
        id,
        jsonEncode({...status, 'cookies': <Object?>[]}),
      );
      throw StateError('Pre-logout revision survived');
    } on ConflictError {
      // Checked before sending any traffic.
    }
  }
  if (await session.store(1, id).file.exists()) {
    throw StateError('Session written');
  }
  final result = await session.items(0, id, 'search', query: '');
  if (result.isNotEmpty) throw StateError('Unexpected result');
  final codes = jsonDecode(
    await File('test/fixtures/live_products.json').readAsString(),
  ) as Map;
  var lookups = 0;
  final blocked = PublicHttpClient(
    dnsLookup: (_) async {
      lookups++;
      return [InternetAddress.loopbackIPv4];
    },
  );
  try {
    final restricted = ProviderSession(
      cookiesDirectory: root,
      secretRedactor: SecretRedactor(),
      httpClient: blocked,
    );
    if (portal) {
      try {
        await ProviderLogin(
          id,
          blocked,
        ).submit({'username': 'test', 'password': ' '});
        throw StateError('Accepted blank credentials');
      } on ValidationError {
        if (lookups != 0) throw StateError('Unexpected login attempt');
      }
      try {
        await restricted.items(1, id, 'purchases');
        throw StateError('Missing session accepted');
      } on UnauthorizedError {
        if (lookups != 0) throw StateError('Unexpected purchase attempt');
      }
    }
    await restricted.items(
      0,
      id,
      'detail',
      externalId: codes.keys.first as String,
    );
    throw StateError('Unexpected connection');
  } on ForbiddenError {
    if (lookups != 1) throw StateError('Missing network policy check');
  } finally {
    blocked.close();
  }
}
