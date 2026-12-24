import 'dart:convert';
import 'dart:io';

import 'package:quickjs/quickjs.dart';

/// One generator per process. Only JSON crosses the boundary. In particular
/// the realm has no native host functions, filesystem or network access.
Future<void> main() async {
  try {
    final runtime = JsRuntime()
      ..memoryLimit = 128 * 1024 * 1024
      ..maxStackSize = 256 * 1024;
    try {
      final context = runtime.newContext();
      String evaluate(String source) {
        runtime.deadlineNanoseconds = QuickJs.nowNanoseconds() + 2000000000;
        final value = context.eval(source, filename: 'provider.js');
        try {
          return value.toDartString();
        } finally {
          value.dispose();
        }
      }

      var first = true;
      await for (final line
          in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
        var response = line;
        if (first) {
          first = false;
          final message = jsonDecode(line) as Map<String, Object?>;
          final args = jsonEncode([message['operation'], message['input']]);
          evaluate(
            '${message['source']! as String}\n;const iterator=provider(...JSON.parse(${jsonEncode(args)}));void 0',
          );
          response = 'null';
        }
        final result = evaluate(
          'JSON.stringify(iterator.next(JSON.parse(${jsonEncode(response)})))',
        );
        if (result.length > 32 * 1024 * 1024) throw const FormatException();
        stdout.add(utf8.encode('$result\n'));
        await stdout.flush();
        if ((jsonDecode(result) as Map<String, Object?>)['done'] == true) break;
      }
    } finally {
      runtime.dispose();
    }
  } catch (_) {
    // Exceptions can contain response data. Only signal failure to the host.
    exitCode = 1;
  }
}
