import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'provider.dart';
import 'provider_pool.dart';

final RegExp _manifestIdPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
final RegExp _railIdPattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$');
final RegExp _settingKeyPattern = RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]{0,63}$');
final RegExp _httpTokenPattern = RegExp(r"^[A-Za-z0-9!#$%&'*+.^_`|~-]+$");
final RegExp _whitespacePattern = RegExp(r'\s');

const Set<String> _validContentRatings = <String>{'safe', 'mixed', 'adult'};
const Set<String> _validInjectionKinds = <String>{'query', 'header', 'cookie'};
const Set<String> _validSettingTypes = <String>{
  'text',
  'string',
  'secret',
  'boolean',
  'number',
  'select',
};
const Set<String> _forbiddenRequestHeaders = <String>{
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
  'proxy-authorization',
};
const Set<String> _forbiddenInjectionHeaders = <String>{
  ..._forbiddenRequestHeaders,
  'cookie',
};
const Set<String> _allowedHttpMethods = <String>{'GET', 'POST'};

/// Validates that [host] is a strict lowercase public hostname suitable for
/// metadata extension `hosts`, `covers`, or `inject.hosts`.
///
/// Rejects schemes, paths, queries, fragments, ports, trailing dots,
/// wildcards, uppercase characters, whitespace, control characters, IPv4/IPv6
/// literals, `localhost`, `.local`, `.internal`, `.home.arpa`, `.lan`,
/// `.localdomain`, and single-label hostnames.
String validateMetadataHostname(String host, {String field = 'host'}) {
  if (host.isEmpty ||
      host != host.trim() ||
      host != host.toLowerCase() ||
      containsControlCharacters(host) ||
      _whitespacePattern.hasMatch(host) ||
      !isValidPublicDomainName(host) ||
      host.endsWith('.lan') ||
      host.endsWith('.localdomain')) {
    throw ValidationError('Invalid $field hostname: "$host".');
  }
  return host;
}

/// Declares how Dart injects a secret setting into outbound extension requests
/// without ever passing the secret value into JavaScript.
final class MetadataCredentialInjection {
  const MetadataCredentialInjection({
    required this.kind,
    required this.name,
    this.hosts,
  });

  factory MetadataCredentialInjection.fromJson(Map<String, Object?> json) {
    final kind = _requireString(json, 'kind');
    final name = _requireString(json, 'name');
    final rawHosts = json['hosts'];
    List<String>? hosts;
    if (rawHosts != null) {
      if (rawHosts is! List) {
        throw const ValidationError('inject.hosts must be a list of hosts.');
      }
      hosts = _parseStrictHostList(rawHosts, field: 'inject.hosts');
      if (hosts.isEmpty) {
        throw const ValidationError('inject.hosts must not be empty.');
      }
    }
    final injection = MetadataCredentialInjection(
      kind: kind,
      name: name,
      hosts: hosts,
    );
    injection.validate();
    return injection;
  }

  /// Injection target: `'query'`, `'header'`, or `'cookie'`.
  final String kind;

  /// Query parameter name, HTTP header name, or cookie name.
  final String name;

  /// Optional subset of `manifest.hosts` eligible to receive this secret.
  /// When `null`, applies to all hosts in `manifest.hosts`.
  final List<String>? hosts;

  /// Validates [kind], [name], and optional [hosts], ensuring any scoped hosts
  /// are a non-empty subset of [allowedManifestHosts] when supplied.
  void validate({Set<String>? allowedManifestHosts}) {
    if (!_validInjectionKinds.contains(kind)) {
      throw ValidationError('Invalid credential injection kind: "$kind".');
    }
    if (name.isEmpty || containsControlCharacters(name)) {
      throw const ValidationError('Invalid credential injection name.');
    }
    switch (kind) {
      case 'query':
        if (_whitespacePattern.hasMatch(name) ||
            name.contains('&') ||
            name.contains('=') ||
            name.contains('#') ||
            name.contains('?')) {
          throw ValidationError('Invalid query injection name: "$name".');
        }
      case 'header':
        if (!_httpTokenPattern.hasMatch(name) ||
            _forbiddenInjectionHeaders.contains(name.toLowerCase())) {
          throw ValidationError('Invalid header injection name: "$name".');
        }
      case 'cookie':
        if (!_httpTokenPattern.hasMatch(name)) {
          throw ValidationError('Invalid cookie injection name: "$name".');
        }
    }
    if (hosts != null) {
      if (hosts!.isEmpty) {
        throw const ValidationError('inject.hosts must not be empty.');
      }
      for (final host in hosts!) {
        validateMetadataHostname(host, field: 'inject.hosts');
        if (allowedManifestHosts != null &&
            !allowedManifestHosts.contains(host)) {
          throw ValidationError(
            'inject.hosts entry "$host" must be declared in manifest.hosts.',
          );
        }
      }
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'name': name,
    if (hosts != null) 'hosts': List<String>.unmodifiable(hosts!),
  };
}

/// Typed schema for a configurable setting declared by a metadata extension.
final class MetadataSettingField {
  const MetadataSettingField({
    required this.key,
    required this.label,
    this.type = 'text',
    this.secret = false,
    this.required = false,
    this.description,
    this.defaultValue,
    this.options = const <String>[],
    this.inject,
  });

  factory MetadataSettingField.fromJson(Map<String, Object?> json) {
    final key = _requireString(json, 'key');
    final label = _requireString(json, 'label');
    final rawSecret = json['secret'];
    if (rawSecret != null && rawSecret is! bool) {
      throw ValidationError('Setting "$key" secret flag must be a boolean.');
    }
    final rawType = json['type'];
    final String type;
    if (rawType == null) {
      type = rawSecret == true ? 'secret' : 'text';
    } else if (rawType is String) {
      type = rawType;
    } else {
      throw ValidationError('Setting "$key" type must be a string.');
    }
    if (type == 'secret' && rawSecret == false) {
      throw ValidationError(
        'Setting "$key" cannot combine type "secret" with secret: false.',
      );
    }
    final secret = rawSecret == true || type == 'secret';
    final rawRequired = json['required'];
    if (rawRequired != null && rawRequired is! bool) {
      throw ValidationError('Setting "$key" required flag must be a boolean.');
    }
    final description = _optionalString(json, 'description');
    final defaultValue = json['defaultValue'];
    if (defaultValue != null &&
        defaultValue is! String &&
        defaultValue is! num &&
        defaultValue is! bool) {
      throw ValidationError(
        'Setting "$key" defaultValue must be a scalar JSON value.',
      );
    }
    final options = _parseStringList(
      json['options'],
      field: 'settings.$key.options',
    );
    final rawInject = json['inject'];
    MetadataCredentialInjection? inject;
    if (rawInject != null) {
      if (rawInject is! Map<String, Object?>) {
        throw ValidationError('Setting "$key" inject must be an object.');
      }
      inject = MetadataCredentialInjection.fromJson(rawInject);
    }
    final field = MetadataSettingField(
      key: key,
      label: label,
      type: type,
      secret: secret,
      required: rawRequired == true,
      description: description,
      defaultValue: defaultValue,
      options: options,
      inject: inject,
    );
    field.validate();
    return field;
  }

  final String key;
  final String label;
  final String type;
  final bool secret;
  final bool required;
  final String? description;
  final Object? defaultValue;
  final List<String> options;
  final MetadataCredentialInjection? inject;

  void validate({Set<String>? allowedManifestHosts}) {
    if (!_settingKeyPattern.hasMatch(key)) {
      throw ValidationError('Invalid setting key: "$key".');
    }
    if (label.trim().isEmpty || containsControlCharacters(label)) {
      throw ValidationError('Setting "$key" must have a valid label.');
    }
    if (!_validSettingTypes.contains(type)) {
      throw ValidationError('Setting "$key" has unsupported type "$type".');
    }
    inject?.validate(allowedManifestHosts: allowedManifestHosts);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'key': key,
    'label': label,
    'type': type,
    'secret': secret,
    'required': required,
    if (description != null) 'description': description,
    if (defaultValue != null) 'defaultValue': defaultValue,
    if (options.isNotEmpty) 'options': List<String>.unmodifiable(options),
    if (inject != null) 'inject': inject!.toJson(),
  };
}

/// Typed definition of a browsable discovery rail exposed by a metadata
/// extension.
final class MetadataRailDefinition {
  const MetadataRailDefinition({
    required this.id,
    required this.label,
    this.description,
    this.mediaType,
    this.sort,
    this.adultOnly = false,
    this.params = const <String, Object?>{},
  });

  factory MetadataRailDefinition.fromJson(Map<String, Object?> json) {
    final id = _requireString(json, 'id');
    final label = _requireString(json, 'label');
    final description = _optionalString(json, 'description');
    final mediaType = _optionalString(json, 'mediaType')?.toLowerCase();
    final sort = _optionalString(json, 'sort');
    final rawAdultOnly = json['adultOnly'];
    if (rawAdultOnly != null && rawAdultOnly is! bool) {
      throw ValidationError('Rail "$id" adultOnly flag must be a boolean.');
    }
    final rawParams = json['params'];
    Map<String, Object?> params = const <String, Object?>{};
    if (rawParams != null) {
      if (rawParams is! Map) {
        throw ValidationError('Rail "$id" params must be an object.');
      }
      params = Map<String, Object?>.unmodifiable(
        Map<String, Object?>.from(rawParams),
      );
    }
    final rail = MetadataRailDefinition(
      id: id,
      label: label,
      description: description,
      mediaType: mediaType,
      sort: sort,
      adultOnly: rawAdultOnly == true,
      params: params,
    );
    rail.validate();
    return rail;
  }

  final String id;
  final String label;
  final String? description;
  final String? mediaType;
  final String? sort;
  final bool adultOnly;
  final Map<String, Object?> params;

  void validate() {
    if (!_railIdPattern.hasMatch(id)) {
      throw ValidationError('Invalid rail ID: "$id".');
    }
    if (label.trim().isEmpty || containsControlCharacters(label)) {
      throw ValidationError('Rail "$id" must have a valid label.');
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'label': label,
    if (description != null) 'description': description,
    if (mediaType != null) 'mediaType': mediaType,
    if (sort != null) 'sort': sort,
    'adultOnly': adultOnly,
    if (params.isNotEmpty) 'params': Map<String, Object?>.unmodifiable(params),
  };
}

/// Strictly validated manifest describing a QuickJS metadata extension.
final class MetadataExtensionManifest {
  MetadataExtensionManifest({
    required this.id,
    required this.name,
    required this.version,
    this.description = '',
    List<String> apps = const <String>[],
    List<String> hosts = const <String>[],
    List<String> covers = const <String>[],
    List<String> media = const <String>[],
    required this.contentRating,
    List<String> languages = const <String>[],
    List<MetadataRailDefinition> rails = const <MetadataRailDefinition>[],
    List<MetadataSettingField> settings = const <MetadataSettingField>[],
  }) : apps = List<String>.unmodifiable(apps),
       hosts = List<String>.unmodifiable(
         _deduplicateHosts(hosts, field: 'hosts'),
       ),
       covers = List<String>.unmodifiable(
         _deduplicateHosts(covers, field: 'covers'),
       ),
       media = List<String>.unmodifiable(media),
       languages = List<String>.unmodifiable(languages),
       rails = List<MetadataRailDefinition>.unmodifiable(rails),
       settings = List<MetadataSettingField>.unmodifiable(settings) {
    if (!_manifestIdPattern.hasMatch(id)) {
      throw ValidationError('Invalid metadata extension ID: "$id".');
    }
    if (name.trim().isEmpty || containsControlCharacters(name)) {
      throw const ValidationError('Manifest name must be non-empty.');
    }
    if (version.trim().isEmpty || containsControlCharacters(version)) {
      throw const ValidationError('Manifest version must be non-empty.');
    }
    if (containsControlCharacters(description)) {
      throw const ValidationError(
        'Manifest description must not contain control characters.',
      );
    }
    if (!_validContentRatings.contains(contentRating)) {
      throw ValidationError(
        'Manifest contentRating must be "safe", "mixed", or "adult" '
        '(got "$contentRating").',
      );
    }
    final seenRailIds = <String>{};
    for (final rail in this.rails) {
      rail.validate();
      if (!seenRailIds.add(rail.id)) {
        throw ValidationError('Duplicate rail ID "${rail.id}".');
      }
    }
    final allowedHostSet = Set<String>.unmodifiable(this.hosts);
    final seenSettingKeys = <String>{};
    for (final field in this.settings) {
      field.validate(allowedManifestHosts: allowedHostSet);
      if (!seenSettingKeys.add(field.key)) {
        throw ValidationError('Duplicate setting key "${field.key}".');
      }
    }
  }

  factory MetadataExtensionManifest.fromJson(
    Map<String, Object?> json, {
    String? fallbackId,
  }) {
    final rawId = json['id'] ?? fallbackId;
    if (rawId is! String || rawId.isEmpty) {
      throw const ValidationError('Manifest id must be a non-empty string.');
    }
    final name = _requireString(json, 'name');
    final version = _requireString(json, 'version');
    final description = _optionalString(json, 'description') ?? '';
    final apps = _parseStringList(json['apps'], field: 'apps', lowercase: true);
    final hosts = _parseStrictHostList(json['hosts'], field: 'hosts');
    final covers = _parseStrictHostList(json['covers'], field: 'covers');
    final media = _parseStringList(
      json['media'],
      field: 'media',
      lowercase: true,
    );
    final contentRating = _requireString(json, 'contentRating');
    final languages = _parseStringList(json['languages'], field: 'languages');
    final rails = _parseObjectList(
      json['rails'],
      field: 'rails',
      parse: MetadataRailDefinition.fromJson,
    );
    final settings = _parseObjectList(
      json['settings'],
      field: 'settings',
      parse: MetadataSettingField.fromJson,
    );
    return MetadataExtensionManifest(
      id: rawId,
      name: name,
      version: version,
      description: description,
      apps: apps,
      hosts: hosts,
      covers: covers,
      media: media,
      contentRating: contentRating,
      languages: languages,
      rails: rails,
      settings: settings,
    );
  }

  final String id;
  final String name;
  final String version;
  final String description;
  final List<String> apps;
  final List<String> hosts;
  final List<String> covers;
  final List<String> media;
  final String contentRating;
  final List<String> languages;
  final List<MetadataRailDefinition> rails;
  final List<MetadataSettingField> settings;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'version': version,
    'description': description,
    'apps': apps,
    'hosts': hosts,
    'covers': covers,
    'media': media,
    'contentRating': contentRating,
    'languages': languages,
    'rails': rails.map((rail) => rail.toJson()).toList(growable: false),
    'settings': settings.map((field) => field.toJson()).toList(growable: false),
  };
}

/// Executes any QuickJS metadata extension `(id, script, manifest)` inside
/// [ProviderPool] with DNS-pinned HTTPS requests, strict multi-host allowlists,
/// HTML/text and JSON support, Dart-only credential injection scoped to
/// `inject.hosts`, and response secret-echo rejection.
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
  }) : _pool = pool ?? _sharedPool,
       _ownsClient = client == null,
       _allowedHosts = Set<String>.unmodifiable(manifest.hosts),
       _client =
           client ??
           PublicHttpClient(
             httpsOnly: true,
             allowedHosts: Set<String>.unmodifiable(manifest.hosts),
             exactHostOnly: true,
             maxRedirects: 0,
             maxResponseBytes: maxResponseBytes,
             timeout: timeout,
           ) {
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
          _secretValues.add(rawValue);
          redactor?.register(rawValue);
          if (field.inject case final MetadataCredentialInjection injection) {
            _injections.add((injection, rawValue));
          }
        }
      } else if (rawValue != null) {
        _publicSettings[field.key] = rawValue;
      }
    }
  }

  /// Default per-response size cap (4 MiB).
  static const int defaultMaxResponseBytes = 4 * 1024 * 1024;

  static final ProviderPool _sharedPool = ProviderPool();

  /// Closes the default shared isolate pool used when no custom [ProviderPool]
  /// is supplied.
  static void closeSharedPool() => _sharedPool.close();

  final String id;
  final String script;
  final MetadataExtensionManifest manifest;
  final int maxResponseBytes;

  final ProviderPool _pool;
  final http.Client _client;
  final bool _ownsClient;
  final Set<String> _allowedHosts;
  final Set<String> _secretKeys = <String>{};
  final List<String> _secretValues = <String>[];
  final List<(MetadataCredentialInjection, String)> _injections =
      <(MetadataCredentialInjection, String)>[];
  final Map<String, Object?> _publicSettings = <String, Object?>{};

  void close() {
    if (_ownsClient) _client.close();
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
      request: _executeRequest,
    );
  }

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

  Future<Map<String, Object?>> _executeRequest(
    Map<String, Object?> plan,
  ) async {
    final host = _resolveAndValidateHost(plan['host']);
    final method = _resolveAndValidateMethod(plan['method'], plan['body']);
    final path = _validateRequestPath(plan['path']);
    final query = _parseValidatedStringMap(plan['query'], field: 'query');
    final headers = _parseValidatedHeaders(plan['headers']);

    final rawBody = plan['body'];
    String? requestBody;
    if (rawBody != null) {
      if (method == 'GET') {
        throw const ForbiddenError('GET requests cannot include a body.');
      }
      if (rawBody is String) {
        requestBody = rawBody;
        _setHeaderIfAbsent(
          headers,
          'content-type',
          'text/plain; charset=utf-8',
        );
      } else {
        requestBody = jsonEncode(rawBody);
        _setHeaderIfAbsent(headers, 'content-type', 'application/json');
      }
    }

    _setHeaderIfAbsent(
      headers,
      'accept',
      'application/json, text/html, text/plain;q=0.9, */*;q=0.1',
    );
    _applyScopedInjections(host, query, headers);

    final url = Uri.https(host, path, query.isEmpty ? null : query);
    final request = http.Request(method, url)..followRedirects = false;
    request.headers.addAll(headers);
    if (requestBody != null) {
      request.body = requestBody;
    }

    final http.Response response;
    try {
      await HostPacer.shared.wait(request.url);
      response = await http.Response.fromStream(await _client.send(request));
    } on DomainError {
      rethrow;
    } catch (_) {
      throw UpstreamError('$id request failed.');
    }

    if (response.bodyBytes.length > maxResponseBytes) {
      throw UpstreamError(
        'Response exceeded maximum allowed size of $maxResponseBytes bytes.',
      );
    }

    final contentType = _normalizeContentType(response.headers['content-type']);
    if (!_isSupportedTextContentType(contentType)) {
      throw UpstreamError('$id returned unsupported content type.');
    }

    final String raw;
    try {
      raw = utf8.decode(response.bodyBytes);
    } on FormatException {
      throw UpstreamError('$id returned invalid UTF-8 response.');
    }

    for (final secret in _secretValues) {
      if (_containsSecret(raw, secret)) {
        throw const UpstreamError('Unexpected credential in response.');
      }
    }

    return <String, Object?>{
      'status': response.statusCode,
      'body': raw,
      'contentType': contentType,
    };
  }

  String _resolveAndValidateHost(Object? rawHost) {
    final String candidate;
    if (rawHost == null) {
      if (_allowedHosts.length == 1) {
        return _allowedHosts.single;
      }
      throw const ForbiddenError(
        'Provider request must specify an allowed host.',
      );
    }
    if (rawHost is! String) {
      throw const ForbiddenError('Invalid provider request host.');
    }
    candidate = rawHost;
    if (!_allowedHosts.contains(candidate)) {
      throw const ForbiddenError('Provider request host is not allowed.');
    }
    return candidate;
  }

  String _resolveAndValidateMethod(Object? rawMethod, Object? body) {
    if (rawMethod == null) {
      return body == null ? 'GET' : 'POST';
    }
    if (rawMethod is! String) {
      throw const ForbiddenError('Invalid provider HTTP method.');
    }
    final upper = rawMethod.toUpperCase();
    if (!_allowedHttpMethods.contains(upper)) {
      throw const ForbiddenError('Unsupported provider HTTP method.');
    }
    return upper;
  }

  String _validateRequestPath(Object? rawPath) {
    if (rawPath is! String ||
        !rawPath.startsWith('/') ||
        rawPath.startsWith('//') ||
        rawPath.contains('://') ||
        rawPath.contains(r'\') ||
        rawPath.contains('?') ||
        rawPath.contains('#') ||
        containsControlCharacters(rawPath) ||
        rawPath
            .split('/')
            .any((segment) => segment == '..' || segment == '.')) {
      throw const ForbiddenError('Invalid provider path.');
    }
    return rawPath;
  }

  Map<String, String> _parseValidatedStringMap(
    Object? raw, {
    required String field,
  }) {
    if (raw == null) return <String, String>{};
    if (raw is! Map) {
      throw ForbiddenError('Provider request $field must be an object.');
    }
    final result = <String, String>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String ||
          value == null ||
          containsControlCharacters(key) ||
          containsControlCharacters(value.toString())) {
        throw ForbiddenError('Invalid provider request $field entry.');
      }
      result[key] = value.toString();
    }
    return result;
  }

  Map<String, String> _parseValidatedHeaders(Object? raw) {
    final parsed = _parseValidatedStringMap(raw, field: 'headers');
    final validated = <String, String>{};
    for (final entry in parsed.entries) {
      if (!_httpTokenPattern.hasMatch(entry.key) ||
          _forbiddenRequestHeaders.contains(entry.key.toLowerCase())) {
        throw const ForbiddenError('Invalid provider request header.');
      }
      validated[entry.key] = entry.value;
    }
    return validated;
  }

  void _applyScopedInjections(
    String host,
    Map<String, String> query,
    Map<String, String> headers,
  ) {
    for (final (injection, value) in _injections) {
      final scopedHosts = injection.hosts ?? manifest.hosts;
      if (!scopedHosts.contains(host)) {
        continue;
      }
      switch (injection.kind) {
        case 'query':
          query[injection.name] = value;
        case 'header':
          headers.removeWhere(
            (key, _) => key.toLowerCase() == injection.name.toLowerCase(),
          );
          headers[injection.name] = value;
        case 'cookie':
          String? existingCookie;
          headers.removeWhere((key, existingValue) {
            if (key.toLowerCase() == 'cookie') {
              existingCookie = existingValue;
              return true;
            }
            return false;
          });
          final pairs = <String>[];
          if (existingCookie != null && existingCookie!.isNotEmpty) {
            for (final part in existingCookie!.split(';')) {
              final trimmed = part.trim();
              if (trimmed.isEmpty) continue;
              final separator = trimmed.indexOf('=');
              final name = separator >= 0
                  ? trimmed.substring(0, separator).trim()
                  : trimmed;
              if (name != injection.name) {
                pairs.add(trimmed);
              }
            }
          }
          pairs.add('${injection.name}=$value');
          headers['cookie'] = pairs.join('; ');
      }
    }
  }
}

bool _containsSecret(String body, String secret) {
  return body.contains(secret) ||
      body.contains(Uri.encodeQueryComponent(secret)) ||
      body.contains(Uri.encodeComponent(secret));
}

void _setHeaderIfAbsent(
  Map<String, String> headers,
  String name,
  String value,
) {
  final lower = name.toLowerCase();
  if (!headers.keys.any((key) => key.toLowerCase() == lower)) {
    headers[name] = value;
  }
}

String _normalizeContentType(String? rawHeader) {
  if (rawHeader == null || rawHeader.isEmpty) return '';
  final semicolon = rawHeader.indexOf(';');
  final mediaType = semicolon >= 0
      ? rawHeader.substring(0, semicolon)
      : rawHeader;
  return mediaType.trim().toLowerCase();
}

bool _isSupportedTextContentType(String contentType) {
  if (contentType.isEmpty) return true;
  if (contentType.startsWith('text/')) return true;
  if (contentType == 'application/json' || contentType.endsWith('+json')) {
    return true;
  }
  if (contentType == 'application/xml' ||
      contentType.endsWith('+xml') ||
      contentType == 'application/xhtml+xml') {
    return true;
  }
  return false;
}

String _requireString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.trim().isEmpty) {
    throw ValidationError('Manifest field "$key" must be a non-empty string.');
  }
  return value;
}

String? _optionalString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String) {
    throw ValidationError('Manifest field "$key" must be a string.');
  }
  return value;
}

List<String> _parseStringList(
  Object? raw, {
  required String field,
  bool lowercase = false,
}) {
  if (raw == null) return const <String>[];
  if (raw is! List) {
    throw ValidationError('Manifest field "$field" must be a list of strings.');
  }
  final result = <String>[];
  for (final item in raw) {
    if (item is! String || item.trim().isEmpty) {
      throw ValidationError(
        'Manifest field "$field" entries must be non-empty strings.',
      );
    }
    final normalized = lowercase ? item.trim().toLowerCase() : item.trim();
    result.add(normalized);
  }
  return List<String>.unmodifiable(result);
}

List<String> _parseStrictHostList(Object? raw, {required String field}) {
  if (raw == null) return const <String>[];
  if (raw is! List) {
    throw ValidationError('Manifest field "$field" must be a list of hosts.');
  }
  final rawHosts = <String>[];
  for (final item in raw) {
    if (item is! String) {
      throw ValidationError('Manifest field "$field" entries must be strings.');
    }
    rawHosts.add(item);
  }
  return _deduplicateHosts(rawHosts, field: field);
}

List<String> _deduplicateHosts(List<String> hosts, {required String field}) {
  final result = <String>[];
  final seen = <String>{};
  for (final host in hosts) {
    final validated = validateMetadataHostname(host, field: field);
    if (seen.add(validated)) {
      result.add(validated);
    }
  }
  return List<String>.unmodifiable(result);
}

List<T> _parseObjectList<T>(
  Object? raw, {
  required String field,
  required T Function(Map<String, Object?>) parse,
}) {
  if (raw == null) return List<T>.unmodifiable(<T>[]);
  if (raw is! List) {
    throw ValidationError('Manifest field "$field" must be a list of objects.');
  }
  final result = <T>[];
  for (final item in raw) {
    if (item is! Map<String, Object?>) {
      throw ValidationError(
        'Manifest field "$field" entries must be JSON objects.',
      );
    }
    result.add(parse(item));
  }
  return List<T>.unmodifiable(result);
}

/// Bind credentials to a host chosen by the application, outside JavaScript.
final class CatalogExtension {
  CatalogExtension(
    this.id,
    this.host, {
    http.Client? client,
    this.querySecret,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 20),
  }) : _client =
           client ??
           PublicHttpClient(
             httpsOnly: true,
             allowedHosts: {host},
             exactHostOnly: true,
             maxRedirects: 0,
             timeout: timeout,
           ),
       _owns = client == null {
    if (querySecret != null && querySecret!.isNotEmpty) {
      redactor?.register(querySecret);
    }
  }
  final String id;
  final String host;
  final String? querySecret;
  final http.Client _client;
  final bool _owns;
  void close() {
    if (_owns) _client.close();
  }

  Future<List<Map<String, Object?>>> items(
    String operation,
    Map<String, Object?> input,
  ) async {
    final extension = await ProviderExtension.load(id);
    final result = await extension.invoke(
      operation,
      input,
      request: (plan) async {
        final query = Map<String, String>.from(plan['query'] as Map? ?? {});
        if (querySecret != null && querySecret!.isNotEmpty) {
          query[plan['credential']! as String] = querySecret!;
        }
        final path = plan['path']! as String;
        if (!path.startsWith('/') ||
            path.startsWith('//') ||
            path.contains(r'\') ||
            containsControlCharacters(path) ||
            path
                .split('/')
                .any((segment) => segment == '..' || segment == '.')) {
          throw const ForbiddenError('Invalid provider path.');
        }
        final url = Uri.https(host, path, query.isEmpty ? null : query);
        final body = plan['body'];
        final request = http.Request(body == null ? 'GET' : 'POST', url)
          ..followRedirects = false
          ..headers['accept'] = 'application/json';
        if (body != null) {
          request.headers['content-type'] = 'application/json';
          request.body = jsonEncode(body);
        }
        final http.Response response;
        try {
          await HostPacer.shared.wait(request.url);
          response = await http.Response.fromStream(
            await _client.send(request),
          );
        } on DomainError {
          rethrow;
        } catch (_) {
          throw UpstreamError('$id request failed.');
        }
        if (response.statusCode == 404) {
          throw NotFoundError('$id item not found.');
        }
        if (response.statusCode == 429) {
          throw RateLimitError('$id rate limit exceeded.');
        }
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw UpstreamError(
            '$id request failed (HTTP ${response.statusCode}).',
          );
        }
        final String raw;
        try {
          raw = utf8.decode(response.bodyBytes);
        } on FormatException {
          throw UpstreamError('$id returned invalid UTF-8 response.');
        }
        if (querySecret != null &&
            querySecret!.isNotEmpty &&
            _containsSecret(raw, querySecret!)) {
          throw const UpstreamError('Unexpected credential in response.');
        }
        return {'body': raw};
      },
    );
    return (result['items']! as List<Object?>).cast<Map<String, Object?>>();
  }
}
