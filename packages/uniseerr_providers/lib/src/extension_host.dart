import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'cookie_header.dart';
import 'login_executor.dart';
import 'manifest.dart';
import 'provider.dart';
import 'provider_pool.dart';
import 'request_transport.dart';

/// Executes any QuickJS metadata extension `(id, script, manifest)` inside
/// [ProviderPool] with DNS-pinned HTTPS requests, strict multi-host allowlists,
/// HTML/text and JSON support, optional operator-configured proxy routing,
/// Dart-only credential injection scoped to `inject.hosts`, and response
/// secret-echo rejection.
final class MetadataExtensionHost {
  MetadataExtensionHost({
    required this.id,
    required this.script,
    required this.manifest,
    ProviderPool? pool,
    http.Client? client,
    Map<String, Object?> settings = const <String, Object?>{},
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
    this.maxResponseBytes = defaultMaxResponseBytes,
    Uri? jpProxyUri,
    bool allowPrivateProxyHost = true,
    this._useProxyOverride,
    http.Client? proxyClient,
    DnsLookup? dnsLookup,
    SocketConnector? socketConnector,
  }) : _pool = pool ?? sharedProviderPool(),
       _redactor = redactor,
       _jpProxyUri = jpProxyUri,
       _ownsClient = client == null,
       _allowedHosts = Set<String>.unmodifiable(manifest.hosts) {
    if (id != manifest.id) {
      throw ValidationError(
        'MetadataExtensionHost id "$id" does not match manifest.id "${manifest.id}".',
      );
    }
    if (maxResponseBytes <= 0) {
      throw ArgumentError.value(
        maxResponseBytes,
        'maxResponseBytes',
        'Must be > 0.',
      );
    }
    if (jpProxyUri != null) {
      redactor?.registerUrl(jpProxyUri.toString());
    }

    // Validate stored settings before allocating any owned HTTP clients.
    for (final field in manifest.settings) {
      final rawValue = settings[field.key];
      final isSensitive = field.secret || field.inject != null;
      if (isSensitive) {
        _secretKeys.add(field.key);
        if (rawValue is String && rawValue.isNotEmpty) {
          if (field.inject != null &&
              field.inject!.kind != 'query' &&
              containsControlCharacters(rawValue)) {
            throw ValidationError(
              'Setting "${field.key}" contains invalid control characters.',
            );
          }
          Map<String, String>? cookiePairs;
          if (field.inject?.kind == 'cookie_header') {
            cookiePairs = parseCookieHeaderPairs(rawValue);
            _secretValues.add(rawValue);
            redactor?.register(rawValue);
            for (final pairValue in cookiePairs.values) {
              if (pairValue.length >= minIndividualCookieSecretLength) {
                _secretValues.add(pairValue);
                redactor?.register(pairValue);
              }
            }
          } else {
            _secretValues.add(rawValue);
            redactor?.register(rawValue);
          }
          if (field.inject case final MetadataCredentialInjection injection) {
            _injections.add((
              key: field.key,
              injection: injection,
              value: rawValue,
              cookiePairs: cookiePairs,
            ));
          }
        }
      } else if (rawValue != null) {
        _publicSettings[field.key] = rawValue;
      }
    }

    if (usesProxy) {
      if (proxyClient != null) {
        _proxyClient = proxyClient;
        _ownsProxyClient = false;
      } else if (jpProxyUri != null) {
        _proxyClient = ConfiguredProxyHttpClient(
          proxyUri: jpProxyUri,
          httpsOnly: true,
          allowedHosts: _allowedHosts,
          exactHostOnly: true,
          allowPrivateProxyHost: allowPrivateProxyHost,
          maxResponseBytes: maxResponseBytes,
          timeout: timeout,
          dnsLookup: dnsLookup,
          socketConnector: socketConnector,
        );
        _ownsProxyClient = true;
      } else {
        throw ServiceUnavailableError(
          'JP_PROXY_URL is not configured for extension "$id".',
        );
      }
    } else {
      _proxyClient = proxyClient;
      _ownsProxyClient = false;
    }

    _client =
        client ??
        PublicHttpClient(
          httpsOnly: true,
          allowedHosts: _allowedHosts,
          exactHostOnly: true,
          maxRedirects: 0,
          maxResponseBytes: maxResponseBytes,
          timeout: timeout,
          dnsLookup: dnsLookup,
          socketConnector: socketConnector,
        );
  }

  /// Default per-response size cap (4 MiB).
  static const int defaultMaxResponseBytes = 4 * 1024 * 1024;

  /// Closes the default shared isolate pool used when no custom [ProviderPool]
  /// is supplied.
  static void closeSharedPool() => closeSharedProviderPool();

  final String id;
  final String script;
  final MetadataExtensionManifest manifest;
  final int maxResponseBytes;

  final ProviderPool _pool;
  final SecretRedactor? _redactor;
  final Uri? _jpProxyUri;
  final bool? _useProxyOverride;
  late final http.Client _client;
  final bool _ownsClient;
  late final http.Client? _proxyClient;
  late final bool _ownsProxyClient;
  final Set<String> _allowedHosts;
  final Set<String> _secretKeys = <String>{};
  final List<String> _secretValues = <String>[];
  final List<ResolvedCredentialInjection> _injections =
      <ResolvedCredentialInjection>[];
  final Map<String, Object?> _publicSettings = <String, Object?>{};

  /// Whether outbound requests route through the configured JP proxy.
  bool get usesProxy {
    final override = _useProxyOverride;
    if (override != null) return override;
    return manifest.jpProxyPolicy == 'always' ||
        (manifest.jpProxyPolicy == 'preferred' && _jpProxyUri != null);
  }

  http.Client get _activeClient => usesProxy ? _proxyClient! : _client;

  void close() {
    if (_ownsClient) _client.close();
    if (_ownsProxyClient) _proxyClient?.close();
  }

  /// Invokes [operation] on the extension inside [ProviderPool].
  ///
  /// Secret and injected setting keys are stripped from [input] (and from
  /// `input['settings']`) before crossing into JavaScript.
  Future<Map<String, Object?>> invoke(
    String operation, [
    Map<String, Object?> input = const <String, Object?>{},
  ]) {
    final sanitizedInput = _sanitizeInput(input);
    return _pool.invoke(
      id,
      script,
      operation,
      sanitizedInput,
      request: (plan) async {
        final response = await executeExtensionRequest(
          extensionId: id,
          plan: plan,
          client: _activeClient,
          allowedHosts: _allowedHosts,
          manifestHosts: manifest.hosts,
          injections: _injections,
          secrets: _secretValues,
          maxResponseBytes: maxResponseBytes,
        );
        return <String, Object?>{
          'status': response.status,
          'body': response.body,
          'contentType': response.contentType,
          'location': ?response.location,
        };
      },
    );
  }

  /// Executes the extension's `manifest.auth.login` flow in an isolated cookie
  /// jar without ever passing raw credential values or `Set-Cookie` headers
  /// into JavaScript.
  Future<MetadataLoginResult> invokeLogin({
    required Map<String, String> credentials,
    int maxRedirects = 5,
  }) => executeMetadataLogin(
    id: id,
    script: script,
    manifest: manifest,
    pool: _pool,
    client: _activeClient,
    allowedHosts: _allowedHosts,
    publicSettings: _publicSettings,
    injections: _injections,
    secretValues: _secretValues,
    maxResponseBytes: maxResponseBytes,
    credentials: credentials,
    redactor: _redactor,
    maxRedirects: maxRedirects,
  );

  Map<String, Object?> _sanitizeInput(Map<String, Object?> input) {
    final sanitized = <String, Object?>{};
    for (final entry in input.entries) {
      if (_secretKeys.contains(entry.key) || entry.key == 'settings') {
        continue;
      }
      sanitized[entry.key] = entry.value;
    }
    final mergedSettings = <String, Object?>{..._publicSettings};
    final rawNestedSettings = input['settings'];
    if (rawNestedSettings is Map) {
      for (final entry in rawNestedSettings.entries) {
        final key = entry.key;
        if (key is String && !_secretKeys.contains(key)) {
          mergedSettings[key] = entry.value;
        }
      }
    }
    if (mergedSettings.isNotEmpty) {
      sanitized['settings'] = mergedSettings;
    }
    return sanitized;
  }
}

/// Binds credentials to a host chosen by the application, outside JavaScript,
/// and delegates request execution to the shared [executeExtensionRequest]
/// transport.
final class CatalogExtension {
  CatalogExtension(
    this.id,
    this.host, {
    this._pool,
    http.Client? client,
    this.querySecret,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
    this.maxResponseBytes = MetadataExtensionHost.defaultMaxResponseBytes,
  }) : _client =
           client ??
           PublicHttpClient(
             httpsOnly: true,
             allowedHosts: {host},
             exactHostOnly: true,
             maxRedirects: 0,
             maxResponseBytes: maxResponseBytes,
             timeout: timeout,
           ),
       _owns = client == null,
       _allowedHosts = Set<String>.unmodifiable(<String>{host}),
       _manifestHosts = List<String>.unmodifiable(<String>[host]),
       _secrets = querySecret != null && querySecret.isNotEmpty
           ? List<String>.unmodifiable(<String>[querySecret])
           : const <String>[] {
    if (maxResponseBytes <= 0) {
      throw ArgumentError.value(
        maxResponseBytes,
        'maxResponseBytes',
        'Must be > 0.',
      );
    }
    if (querySecret != null && querySecret!.isNotEmpty) {
      redactor?.register(querySecret);
    }
  }

  final String id;
  final String host;
  final String? querySecret;
  final int maxResponseBytes;
  final ProviderPool? _pool;
  final http.Client _client;
  final bool _owns;
  final Set<String> _allowedHosts;
  final List<String> _manifestHosts;
  final List<String> _secrets;

  void close() {
    if (_owns) _client.close();
  }

  Future<List<Map<String, Object?>>> items(
    String operation,
    Map<String, Object?> input,
  ) async {
    final extension = await ProviderExtension.load(id, pool: _pool);
    final result = await extension.invoke(
      operation,
      input,
      pool: _pool,
      request: (plan) async {
        final injections = <ResolvedCredentialInjection>[];
        if (querySecret != null && querySecret!.isNotEmpty) {
          final rawCredential = plan['credential'];
          if (rawCredential is! String ||
              !isValidQueryParameterName(rawCredential)) {
            throw const ForbiddenError(
              'Invalid provider credential query parameter.',
            );
          }
          injections.add((
            key: rawCredential,
            injection: MetadataCredentialInjection(
              kind: 'query',
              name: rawCredential,
              hosts: _manifestHosts,
            ),
            value: querySecret!,
            cookiePairs: null,
          ));
        }
        final response = await executeExtensionRequest(
          extensionId: id,
          plan: plan,
          client: _client,
          allowedHosts: _allowedHosts,
          manifestHosts: _manifestHosts,
          injections: injections,
          secrets: _secrets,
          maxResponseBytes: maxResponseBytes,
          defaultAccept: 'application/json',
          throwOnHttpError: true,
        );
        return <String, Object?>{'body': response.body};
      },
    );
    return (result['items']! as List<Object?>).cast<Map<String, Object?>>();
  }
}
