import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:meta/meta.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import 'px_manifest.dart';
import 'px_package_loader.dart';

const Set<String> _allowedFetchMethods = <String>{
  'GET',
  'HEAD',
  'POST',
  'PUT',
  'PATCH',
  'DELETE',
  'OPTIONS',
};

/// Paginated catalog response returned by `browse` and `search`.
@immutable
final class PxCatalogPage {
  const PxCatalogPage({required this.items, required this.hasMore});

  final List<FulfillmentCatalogItem> items;
  final bool hasMore;

  Map<String, Object?> toJson() => <String, Object?>{
    'items': items.map((item) => item.toJson()).toList(growable: false),
    'hasMore': hasMore,
  };
}

/// Executes `.px` extension scripts inside isolated per-invocation QuickJS-ng
/// runtimes with strict host egress and read-only settings bridging.
final class PxExtensionRuntime {
  PxExtensionRuntime({
    required this.httpExecutor,
    JsRuntimeLimits? limits,
    this.maxFetchResponseBytes = defaultMaxFetchResponseBytes,
    this.maxFetchRequestBodyBytes = defaultMaxFetchRequestBodyBytes,
    this.maxTotalFetches = defaultMaxTotalFetches,
    this.maxConcurrentFetches = defaultMaxConcurrentFetches,
    SecretRedactor? redactor,
  }) : limits =
           limits ??
           JsRuntimeLimits.defaults(
             memoryLimitBytes: 64 * 1024 * 1024,
             maxStackBytes: 256 * 1024,
             operationDeadline: const Duration(seconds: 30),
           ),
       _redactor = redactor ?? SecretRedactor() {
    if (maxTotalFetches < 1) {
      throw ArgumentError.value(
        maxTotalFetches,
        'maxTotalFetches',
        'Must be >= 1.',
      );
    }
    if (maxConcurrentFetches < 1) {
      throw ArgumentError.value(
        maxConcurrentFetches,
        'maxConcurrentFetches',
        'Must be >= 1.',
      );
    }
  }

  static const int defaultMaxFetchResponseBytes = 10 * 1024 * 1024;
  static const int defaultMaxFetchRequestBodyBytes = 1024 * 1024;
  static const int defaultMaxTotalFetches = 32;
  static const int defaultMaxConcurrentFetches = 4;
  static const int maxPlanEntries = 2000;
  static const int maxPlanTotalBytes = 8 * 1024 * 1024 * 1024;

  final OutboundHttpExecutor httpExecutor;
  final JsRuntimeLimits limits;
  final int maxFetchResponseBytes;
  final int maxFetchRequestBodyBytes;
  final int maxTotalFetches;
  final int maxConcurrentFetches;
  final SecretRedactor _redactor;

  final Map<String, ExtensionCookieJar> _cookieJarsByExtension =
      <String, ExtensionCookieJar>{};

  /// Calls the extension's `browse({ sort, page, filters })` entrypoint.
  Future<PxCatalogPage> browse({
    required String extensionKey,
    required PxPackage package,
    String sort = '',
    int page = 1,
    Map<String, Object?> filters = const <String, Object?>{},
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    if (page < 1) {
      throw const ValidationError('page must be >= 1.');
    }
    final result = await _invokeFunction(
      extensionKey: extensionKey,
      package: package,
      functionName: 'browse',
      arguments: <Object?>[
        <String, Object?>{
          if (sort.isNotEmpty) 'sort': sort,
          'page': page,
          'filters': filters,
        },
      ],
      settings: settings,
    );
    return _parseCatalogPage(result, 'browse');
  }

  /// Calls the extension's `search(query, { page, filters })` entrypoint.
  Future<PxCatalogPage> search({
    required String extensionKey,
    required PxPackage package,
    required String query,
    int page = 1,
    Map<String, Object?> filters = const <String, Object?>{},
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    if (page < 1) {
      throw const ValidationError('page must be >= 1.');
    }
    final result = await _invokeFunction(
      extensionKey: extensionKey,
      package: package,
      functionName: 'search',
      arguments: <Object?>[
        query,
        <String, Object?>{'page': page, 'filters': filters},
      ],
      settings: settings,
    );
    return _parseCatalogPage(result, 'search');
  }

  /// Calls the extension's `getWorkDetail(externalId)` entrypoint.
  Future<FulfillmentCatalogDetail> getWorkDetail({
    required String extensionKey,
    required PxPackage package,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    if (externalId.trim().isEmpty) {
      throw const ValidationError('externalId must not be empty.');
    }
    final result = await _invokeFunction(
      extensionKey: extensionKey,
      package: package,
      functionName: 'getWorkDetail',
      arguments: <Object?>[externalId],
      settings: settings,
    );
    try {
      final json = requireStringKeyMap(result, 'getWorkDetail');
      return FulfillmentCatalogDetail.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Extension returned invalid work detail: ${error.message}',
      );
    }
  }

  /// Calls the extension's `getDownloadPlan(externalId)` entrypoint and
  /// validates every emitted URL and relative path against manifest policy.
  Future<DownloadPlan> getDownloadPlan({
    required String extensionKey,
    required PxPackage package,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    if (externalId.trim().isEmpty) {
      throw const ValidationError('externalId must not be empty.');
    }
    final result = await _invokeFunction(
      extensionKey: extensionKey,
      package: package,
      functionName: 'getDownloadPlan',
      arguments: <Object?>[externalId],
      settings: settings,
    );
    final DownloadPlan plan;
    try {
      final json = requireStringKeyMap(result, 'getDownloadPlan');
      plan = DownloadPlan.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Extension returned invalid download plan: ${error.message}',
      );
    }
    _validateDownloadPlan(plan, package.manifest);
    return plan;
  }

  /// Clears the isolated in-memory cookie jar for [extensionKey].
  void clearCookies(String extensionKey) {
    _cookieJarsByExtension.remove(extensionKey)?.clear();
  }

  /// Clears all extension cookie jars held by this runtime.
  void clearAllCookies() {
    for (final jar in _cookieJarsByExtension.values) {
      jar.clear();
    }
    _cookieJarsByExtension.clear();
  }

  Future<Object?> _invokeFunction({
    required String extensionKey,
    required PxPackage package,
    required String functionName,
    required List<Object?> arguments,
    required Map<String, Object?> settings,
  }) async {
    _registerEphemeralSecretSettings(settings);
    final manifest = package.manifest;
    final cookieJar = _cookieJarsByExtension.putIfAbsent(
      extensionKey,
      ExtensionCookieJar.new,
    );
    final runtime = SourceJsRuntime(limits: limits, name: manifest.id);
    final fetchBudget = _FetchBudget(
      maxTotalFetches: maxTotalFetches,
      maxConcurrentFetches: maxConcurrentFetches,
    );
    try {
      runtime.bridge.registerAsync(
        'phonarrHost.fetch',
        (List<Object?> args) => _handleHostFetch(
          args: args,
          manifest: manifest,
          cookieJar: cookieJar,
          fetchBudget: fetchBudget,
        ),
      );
      _installReadOnlyHostBootstrap(runtime, settings);
      await runtime.evaluate(
        '${package.script}\n;void 0;',
        filename: '${manifest.id}/main.js',
      );
      return await runtime.call(functionName, arguments);
    } on JsRuntimeException catch (error) {
      throw _mapRuntimeException(error);
    } finally {
      fetchBudget.dispose();
      runtime.dispose();
    }
  }

  static const int maxSettingsNestingDepth = 16;

  static bool _isSecretLikeSettingKey(String key) {
    final lower = key.toLowerCase();
    return lower.contains('secret') ||
        lower.contains('password') ||
        lower.contains('apikey') ||
        lower.contains('api_key') ||
        lower.contains('token') ||
        lower.contains('cookie');
  }

  void _registerEphemeralSecretSettings(
    Object? value, {
    bool insideSecretKey = false,
    int depth = 0,
  }) {
    if (value == null || depth > maxSettingsNestingDepth) {
      return;
    }
    if (value is Map) {
      if (depth == maxSettingsNestingDepth) {
        return;
      }
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          continue;
        }
        _registerEphemeralSecretSettings(
          entry.value,
          insideSecretKey: insideSecretKey || _isSecretLikeSettingKey(key),
          depth: depth + 1,
        );
      }
      return;
    }
    if (value is List) {
      if (depth == maxSettingsNestingDepth) {
        return;
      }
      for (final item in value) {
        _registerEphemeralSecretSettings(
          item,
          insideSecretKey: insideSecretKey,
          depth: depth + 1,
        );
      }
      return;
    }
    if (insideSecretKey &&
        value is String &&
        value.isNotEmpty &&
        value != '[REDACTED]') {
      _redactor.registerEphemeral(value);
    }
  }

  static void _assertMaxNestingDepth(Object? value, int depth) {
    if (depth > maxSettingsNestingDepth) {
      throw const ValidationError(
        'Extension settings exceed maximum nesting depth of $maxSettingsNestingDepth.',
      );
    }
    if (value is Map) {
      for (final entry in value.values) {
        _assertMaxNestingDepth(entry, depth + 1);
      }
    } else if (value is List) {
      for (final item in value) {
        _assertMaxNestingDepth(item, depth + 1);
      }
    }
  }

  void _installReadOnlyHostBootstrap(
    SourceJsRuntime runtime,
    Map<String, Object?> settings,
  ) {
    _assertMaxNestingDepth(settings, 0);
    final encodedSettingsJson = jsonEncode(settings);
    final escapedJsonLiteral = jsonEncode(encodedSettingsJson)
        .replaceAll('\u2028', r'\u2028')
        .replaceAll('\u2029', r'\u2029');
    final bootstrapScript =
        '''
(function () {
  function deepFreeze(value, depth) {
    if (depth > $maxSettingsNestingDepth) {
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

  Future<Map<String, Object?>> _handleHostFetch({
    required List<Object?> args,
    required PxManifest manifest,
    required ExtensionCookieJar cookieJar,
    required _FetchBudget fetchBudget,
  }) async {
    if (args.isEmpty || args.first is! Map) {
      throw const HostCallError(
        'phonarrHost.fetch expects an options object with a "url" string.',
      );
    }
    final Map<String, Object?> options;
    try {
      options = requireStringKeyMap(args.first, 'fetchOptions');
    } on FormatException catch (error) {
      throw HostCallError(error.message);
    }

    final rawUrl = options['url'];
    if (rawUrl is! String || rawUrl.trim().isEmpty) {
      throw const HostCallError(
        'phonarrHost.fetch requires a non-empty string "url".',
      );
    }

    final rawMethod = options['method'];
    final method = rawMethod == null
        ? 'GET'
        : rawMethod is String
        ? rawMethod.trim().toUpperCase()
        : throw const HostCallError(
            'phonarrHost.fetch "method" must be a string.',
          );
    if (!_allowedFetchMethods.contains(method)) {
      throw HostCallError('Unsupported HTTP method "$method".');
    }

    final Map<String, String> headers;
    try {
      headers = sanitizeHttpHeaders(options['headers']);
    } on DomainError catch (error) {
      throw HostCallError(error.message);
    }

    await fetchBudget.acquire();
    try {
      final bodyBytes = _decodeFetchBody(options['body']);
      final result = await httpExecutor.execute(
        url: rawUrl,
        method: method,
        headers: headers,
        bodyBytes: bodyBytes,
        allowedHosts: manifest.allowedHosts,
        jpProxyPolicy: manifest.jpProxyPolicy,
        maxBytes: maxFetchResponseBytes,
        cookieJar: cookieJar,
      );
      return <String, Object?>{
        'status': result.statusCode,
        'ok': result.statusCode >= 200 && result.statusCode < 300,
        'url': result.finalUrl,
        'headers': result.headers,
        'body': utf8.decode(result.bodyBytes, allowMalformed: true),
      };
    } on DomainError catch (error) {
      throw HostCallError(
        _redactor.redactString(error.message),
        details: <String, Object?>{
          'code': error.code,
          'statusCode': error.statusCode,
        },
      );
    } finally {
      fetchBudget.release();
    }
  }

  Uint8List? _decodeFetchBody(Object? rawBody) {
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
    if (bytes.length > maxFetchRequestBodyBytes) {
      throw HostCallError(
        'Request body exceeds maximum size of $maxFetchRequestBodyBytes bytes.',
      );
    }
    return bytes;
  }

  PxCatalogPage _parseCatalogPage(Object? rawResult, String operation) {
    try {
      final json = requireStringKeyMap(rawResult, operation);
      final rawItems = json['items'];
      if (rawItems is! List) {
        throw FormatException('Expected list for "$operation.items".');
      }
      final rawHasMore = json['hasMore'];
      if (rawHasMore is! bool) {
        throw FormatException('Expected bool for "$operation.hasMore".');
      }
      final items = rawItems
          .map(
            (item) => FulfillmentCatalogItem.fromJson(
              requireStringKeyMap(item, '$operation.items[]'),
            ),
          )
          .toList(growable: false);
      return PxCatalogPage(items: items, hasMore: rawHasMore);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Extension "$operation" returned invalid page payload: ${error.message}',
      );
    }
  }

  void _validateDownloadPlan(DownloadPlan plan, PxManifest manifest) {
    var cumulativeBytes = 0;
    switch (plan) {
      case ArchiveDownloadPlan(:final volumes):
        if (volumes.isEmpty) {
          throw const UpstreamError(
            'Extension archive download plan must contain at least one volume.',
          );
        }
        if (volumes.length > maxPlanEntries) {
          throw const UpstreamError(
            'Extension archive download plan exceeds maximum of $maxPlanEntries volumes.',
          );
        }
        for (final volume in volumes) {
          validateAllowedPublicHttpUrl(
            volume.url,
            allowedHosts: manifest.allowedHosts,
          );
          validateStrictFilename(volume.filename);
          sanitizeHttpHeaders(volume.headers);
          final sizeBytes = volume.sizeBytes;
          if (sizeBytes != null) {
            if (sizeBytes < 0) {
              throw const UpstreamError(
                'Extension download volume sizeBytes must not be negative.',
              );
            }
            if (sizeBytes > maxPlanTotalBytes - cumulativeBytes) {
              throw const UpstreamError(
                'Extension download plan exceeds maximum total size of $maxPlanTotalBytes bytes.',
              );
            }
            cumulativeBytes += sizeBytes;
          }
        }
      case FileTreeDownloadPlan(:final files):
        if (files.isEmpty) {
          throw const UpstreamError(
            'Extension file_tree download plan must contain at least one file.',
          );
        }
        if (files.length > maxPlanEntries) {
          throw const UpstreamError(
            'Extension file_tree download plan exceeds maximum of $maxPlanEntries files.',
          );
        }
        for (final file in files) {
          validateAllowedPublicHttpUrl(
            file.url,
            allowedHosts: manifest.allowedHosts,
          );
          validateStrictRelativePath(file.relativePath);
          sanitizeHttpHeaders(file.headers);
          final sizeBytes = file.sizeBytes;
          if (sizeBytes != null) {
            if (sizeBytes < 0) {
              throw const UpstreamError(
                'Extension download file sizeBytes must not be negative.',
              );
            }
            if (sizeBytes > maxPlanTotalBytes - cumulativeBytes) {
              throw const UpstreamError(
                'Extension download plan exceeds maximum total size of $maxPlanTotalBytes bytes.',
              );
            }
            cumulativeBytes += sizeBytes;
          }
        }
    }
  }

  DomainError _mapRuntimeException(JsRuntimeException error) {
    final safeMessage = _redactor.redactString(error.failure.message);
    return switch (error.reason) {
      JsFailureReason.deadline => const UpstreamError(
        'Extension operation exceeded its execution deadline.',
        code: 'extension_timeout',
      ),
      JsFailureReason.memoryLimit => const ServiceUnavailableError(
        'Extension exceeded its JavaScript memory limit.',
        code: 'extension_memory_limit',
      ),
      JsFailureReason.stackLimit => const UpstreamError(
        'Extension exceeded its JavaScript stack limit.',
        code: 'extension_stack_limit',
      ),
      JsFailureReason.cancelled => const ServiceUnavailableError(
        'Extension operation was cancelled.',
        code: 'extension_cancelled',
      ),
      JsFailureReason.neverSettles => const UpstreamError(
        'Extension returned a promise that could never settle.',
        code: 'extension_never_settles',
      ),
      JsFailureReason.runtimeClosed => const ServiceUnavailableError(
        'Extension runtime is closed.',
        code: 'extension_runtime_closed',
      ),
      JsFailureReason.sourceError => UpstreamError(
        'Extension error: $safeMessage',
        code: 'extension_error',
      ),
    };
  }
}

final class _FetchBudget {
  _FetchBudget({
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
