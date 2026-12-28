import 'dart:async';

import 'package:test/test.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:uniseerr_providers/uniseerr_providers.dart';

void main() {
  const source = '''
function* provider(operation,input){
  if (typeof process !== "undefined" || typeof require !== "undefined" || typeof fetch !== "undefined" || typeof std !== "undefined" || typeof os !== "undefined") throw Error();
  if(globalThis.user) throw Error("state leaked");
  globalThis.user=input.user;
  const response=yield {key:input.user};
  return {user:globalThis.user,answer:response.body};
}''';

  test(
    'one isolate suspends 100 providers concurrently, even beyond idle expiry',
    () async {
      final pool = ProviderPool(
        workers: 1,
        idle: const Duration(milliseconds: 5),
      );
      addTearDown(pool.close);
      final gate = Completer<void>();
      final ready = Completer<void>();
      var count = 0;
      final calls = List.generate(
        100,
        (i) => pool.invoke(
          'store$i',
          source,
          'search',
          {'user': i},
          request: (plan) async {
            if (++count == 100) ready.complete();
            await gate.future;
            return {'body': plan['key']};
          },
        ),
      );
      await ready.future.timeout(const Duration(seconds: 10));
      gate.complete();
      final results = await Future.wait(calls);
      for (var i = 0; i < 100; i++) {
        expect(results[i], {'user': i, 'answer': i});
      }
    },
  );

  test(
    'concurrent users on one runtime resume out of order in private contexts',
    () async {
      final pool = ProviderPool(workers: 1);
      addTearDown(pool.close);
      final gate = Completer<Map<String, Object?>>();
      final ready = Completer<void>();
      final first = pool.invoke(
        'shared',
        source,
        'search',
        {'user': 'first'},
        request: (_) {
          ready.complete();
          return gate.future;
        },
      );
      await ready.future;
      final second = await pool.invoke('shared', source, 'search', {
        'user': '日本語',
      }, request: (_) async => {'body': 2});
      expect(second, {'user': '日本語', 'answer': 2});
      gate.complete({'body': 1});
      expect(await first, {'user': 'first', 'answer': 1});
    },
  );

  test(
    'interrupts and exceptions are redacted and the runtime recovers',
    () async {
      final pool = ProviderPool(workers: 1);
      addTearDown(pool.close);
      for (final code in ['throw Error("private fixture")', 'while(true){}']) {
        await expectLater(
          pool.invoke('shared', 'function* provider(){ $code }', 'test', {}),
          throwsA(
            isA<UpstreamError>().having(
              (error) => error.toString(),
              'message',
              isNot(contains('private fixture')),
            ),
          ),
        );
      }
      expect(
        await pool.invoke(
          'shared',
          'function* provider(){return {ok:true}}',
          'test',
          {},
        ),
        {'ok': true},
      );
    },
  );
  test('requests to a second domain bypass the first domain queue', () async {
    final pacer = HostPacer(spacing: const Duration(milliseconds: 20));
    final order = <String>[];
    await Future.wait([
      for (final host in ['a', 'a', 'b'])
        pacer.wait(Uri.https('$host.example')).then((_) {
          order.add(host);
        }),
    ]);
    expect(order, ['a', 'b', 'a']);
  });

  test(
    'evict removes idle engine immediately without disturbing peers',
    () async {
      final pool = ProviderPool(
        workers: 1,
        idle: const Duration(minutes: 5),
        maxInactiveEngines: 4,
      );
      addTearDown(pool.close);

      const trivial = 'function* provider(){return {ok:true}}';
      await pool.invoke('alpha', trivial, 'test', {});
      await pool.invoke('beta', trivial, 'test', {});
      expect(await pool.debugEngineIdsFor('alpha'), {'alpha', 'beta'});

      pool.evict('alpha');
      expect(await pool.debugEngineIdsFor('alpha'), {'beta'});
    },
  );

  test('evict during in-flight call lets it finish and forces fresh engine for new calls', () async {
    final pool = ProviderPool(
      workers: 1,
      idle: const Duration(minutes: 5),
      maxInactiveEngines: 4,
    );
    addTearDown(pool.close);

    final suspended = Completer<void>();
    final release = Completer<Map<String, Object?>>();
    final oldCall = pool.invoke(
      'target',
      'function* provider(){ const r = yield { step: 1 }; return { version: "old", r: r.body }; }',
      'run',
      {},
      request: (_) {
        suspended.complete();
        return release.future;
      },
    );
    await suspended.future;

    pool.evict('target');
    expect(await pool.debugEngineIdsFor('target'), isEmpty);

    final newCall = await pool.invoke(
      'target',
      'function* provider(){ return { version: "new" }; }',
      'run',
      {},
    );
    expect(newCall, {'version': 'new'});
    expect(await pool.debugEngineIdsFor('target'), {'target'});

    release.complete({'body': 'done'});
    expect(await oldCall, {'version': 'old', 'r': 'done'});
    expect(await pool.debugEngineIdsFor('target'), {'target'});
  });

  test(
    'bounded LRU eviction drops least recently used inactive engine',
    () async {
      final pool = ProviderPool(
        workers: 1,
        idle: const Duration(minutes: 5),
        maxInactiveEngines: 2,
      );
      addTearDown(pool.close);

      const trivial = 'function* provider(){return {ok:true}}';
      await pool.invoke('one', trivial, 'test', {});
      await pool.invoke('two', trivial, 'test', {});
      expect(await pool.debugEngineIdsFor('one'), {'one', 'two'});

      // Touch "one" so "two" becomes the least recently used engine.
      await pool.invoke('one', trivial, 'test', {});
      await pool.invoke('three', trivial, 'test', {});
      expect(await pool.debugEngineIdsFor('one'), {'one', 'three'});
    },
  );
}
