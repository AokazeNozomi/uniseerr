import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

Future<ProcessResult> runProvider(String script) async {
  final config = (await Isolate.packageConfig)!;
  final runner = config.resolve(
    'provider_runner/bundle/bin/runner${Platform.isWindows ? '.exe' : ''}',
  );
  final worker = await Process.start(runner.toFilePath(), []);
  worker.stdin.writeln(
    jsonEncode({
      'source': script,
      'operation': 'example',
      'input': {'name': '日本語'},
    }),
  );
  await worker.stdin.close();
  final output = worker.stdout.transform(utf8.decoder).join();
  final errors = worker.stderr.transform(utf8.decoder).join();
  return ProcessResult(
    worker.pid,
    await worker.exitCode,
    await output,
    await errors,
  );
}

void main() {
  test(
    'only JavaScript intrinsics are available and JSON preserves Unicode',
    () async {
      final result = await runProvider('''
function* provider(operation,input) {
  return {operation, name:input.name, globals:[typeof process,typeof require,typeof fetch,typeof std,typeof os]};
}''');
      expect(result.exitCode, 0);
      expect(jsonDecode(result.stdout as String), {
        'done': true,
        'value': {
          'operation': 'example',
          'name': '日本語',
          'globals': List.filled(5, 'undefined'),
        },
      });
    },
  );
  test('exceptions never echo provider data', () async {
    final result = await runProvider(
      'function* provider(){ throw Error("private fixture"); }',
    );
    expect(result.exitCode, isNot(0));
    expect(result.stdout, isEmpty);
    expect(result.stderr, isEmpty);
  });
  test('engine interrupts runaway scripts', () async {
    final result = await runProvider('function* provider(){while(true){} }');
    expect(result.exitCode, isNot(0));
    expect(result.stdout, isEmpty);
  }, timeout: const Timeout(Duration(seconds: 10)));
}
