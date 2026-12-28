import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

/// Allowed HTTP methods exposed via `phonarrHost.fetch`.
const Set<String> allowedPxFetchMethods = <String>{
  'GET',
  'HEAD',
  'POST',
  'PUT',
  'PATCH',
  'DELETE',
  'OPTIONS',
};

/// Maximum JSON nesting depth permitted inside per-extension settings passed
/// to QuickJS-ng.
const int maxPxSettingsNestingDepth = 16;

/// Throws [ValidationError] when [value] exceeds [maxPxSettingsNestingDepth].
void assertSettingsNestingDepth(Object? value, [int depth = 0]) {
  if (depth > maxPxSettingsNestingDepth) {
    throw const ValidationError(
      'Extension settings exceed maximum nesting depth of '
      '$maxPxSettingsNestingDepth.',
    );
  }
  if (value is Map) {
    for (final entry in value.values) {
      assertSettingsNestingDepth(entry, depth + 1);
    }
  } else if (value is List) {
    for (final item in value) {
      assertSettingsNestingDepth(item, depth + 1);
    }
  }
}

/// Decodes a `phonarrHost.fetch` body argument while enforcing [maxBytes].
Uint8List? decodePxFetchBody(Object? rawBody, {required int maxBytes}) {
  if (rawBody == null) {
    return null;
  }
  final Uint8List bytes;
  if (rawBody is String) {
    bytes = Uint8List.fromList(utf8.encode(rawBody));
  } else if (rawBody is Uint8List) {
    bytes = rawBody;
  } else if (rawBody is List<int>) {
    bytes = Uint8List.fromList(rawBody);
  } else {
    throw const HostCallError(
      'phonarrHost.fetch "body" must be a string or byte array.',
    );
  }
  if (bytes.length > maxBytes) {
    throw HostCallError(
      'Request body exceeds maximum size of $maxBytes bytes.',
    );
  }
  return bytes;
}

/// Installs the frozen `phonarrHost` wrapper and deeply frozen settings
/// snapshot inside a fresh QuickJS-ng [runtime].
void installReadOnlyHostBootstrap(
  SourceJsRuntime runtime,
  Map<String, Object?> settings,
) {
  assertSettingsNestingDepth(settings);
  final encodedSettingsJson = jsonEncode(settings);
  final escapedJsonLiteral = jsonEncode(encodedSettingsJson)
      .replaceAll('\u2028', r'\u2028')
      .replaceAll('\u2029', r'\u2029');
  final bootstrapScript =
      '''
(function () {
  function deepFreeze(value, depth) {
    if (depth > $maxPxSettingsNestingDepth) {
      return value;
    }
    if (value && typeof value === 'object') {
      Object.freeze(value);
      const keys = Object.keys(value);
      for (let index = 0; index < keys.length; index++) {
        deepFreeze(value[keys[index]], depth + 1);
      }
    }
    return value;
  }
  const settingsSnapshot = deepFreeze(JSON.parse($escapedJsonLiteral), 0);
  const host = globalThis.phonarrHost;
  const rawFetch = host.fetch;
  host.fetch = async function fetch(input, init) {
    let options;
    if (typeof input === 'string') {
      if (init !== undefined && (init === null || typeof init !== 'object' || Array.isArray(init))) {
        throw new TypeError('phonarrHost.fetch init must be an object.');
      }
      const initObj = init || {};
      options = { url: input };
      if (initObj.method !== undefined) options.method = initObj.method;
      if (initObj.headers !== undefined) options.headers = initObj.headers;
      if (initObj.body !== undefined) options.body = initObj.body;
    } else if (input && typeof input === 'object' && !Array.isArray(input)) {
      options = input;
    } else {
      throw new TypeError('phonarrHost.fetch expects a URL string or options object.');
    }
    const rawResponse = await rawFetch(options);
    const bodyText = typeof rawResponse.body === 'string' ? rawResponse.body : '';
    const responseHeaders = deepFreeze(
      rawResponse.headers && typeof rawResponse.headers === 'object'
        ? Object.assign({}, rawResponse.headers)
        : {},
      0
    );
    return Object.freeze({
      status: rawResponse.status,
      ok: Boolean(rawResponse.ok),
      url: rawResponse.url,
      headers: responseHeaders,
      body: bodyText,
      text: function text() {
        return Promise.resolve(bodyText);
      },
      json: function json() {
        return new Promise(function (resolve, reject) {
          try {
            resolve(JSON.parse(bodyText));
          } catch (error) {
            reject(error);
          }
        });
      },
    });
  };
  host.getSettings = function getSettings() {
    return settingsSnapshot;
  };
  Object.freeze(host);
  Object.defineProperty(globalThis, 'phonarrHost', {
    value: host,
    writable: false,
    configurable: false,
    enumerable: true,
  });
})();
''';
  runtime.evaluateSync(bootstrapScript, filename: '<phonarr-host-bootstrap>');
}

/// Bounds total and concurrent `phonarrHost.fetch` calls within a single
/// extension invocation.
final class PxFetchBudget {
  PxFetchBudget({
    required this.maxTotalFetches,
    required this.maxConcurrentFetches,
  });

  final int maxTotalFetches;
  final int maxConcurrentFetches;
  int _totalFetches = 0;
  int _activeFetches = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();
  bool _disposed = false;

  Future<void> acquire() async {
    if (_disposed) {
      throw const HostCallError('Extension invocation has ended.');
    }
    if (_totalFetches >= maxTotalFetches) {
      throw HostCallError(
        'Extension exceeded maximum fetch limit ($maxTotalFetches per invocation).',
        details: const <String, Object?>{
          'code': 'fetch_limit_exceeded',
          'statusCode': 429,
        },
      );
    }
    _totalFetches += 1;
    if (_activeFetches < maxConcurrentFetches) {
      _activeFetches += 1;
      return;
    }
    final waiter = Completer<void>();
    _waiters.addLast(waiter);
    await waiter.future;
    if (_disposed) {
      throw const HostCallError('Extension invocation has ended.');
    }
  }

  void release() {
    if (_disposed) {
      return;
    }
    if (_waiters.isNotEmpty) {
      final next = _waiters.removeFirst();
      if (!next.isCompleted) {
        next.complete();
      }
      return;
    }
    if (_activeFetches > 0) {
      _activeFetches -= 1;
    }
  }

  void dispose() {
    _disposed = true;
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeFirst();
      if (!waiter.isCompleted) {
        waiter.completeError(
          const HostCallError('Extension invocation has ended.'),
        );
      }
    }
    _activeFetches = 0;
  }
}
