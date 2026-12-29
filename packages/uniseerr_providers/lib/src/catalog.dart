import 'dart:convert';
import 'dart:typed_data';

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
const Set<String> _validJpProxyPolicies = <String>{
  'never',
  'preferred',
  'always',
};
const Set<String> _validInjectionKinds = <String>{
  'query',
  'header',
  'cookie',
  'cookie_header',
};
const Set<String> _validAuthFieldTypes = <String>{'text', 'secret'};
const Set<String> _redirectStatusCodes = <String>{
  '301',
  '302',
  '303',
  '307',
  '308',
};
const int _minIndividualCookieSecretLength = 8;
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

/// Parses and strictly validates a semicolon-separated HTTP `Cookie` header
/// into ordered `name -> value` pairs.
///
/// Rejects empty values, control characters, malformed segments without `=`,
/// empty cookie names, and non-token cookie names.
Map<String, String> parseCookieHeaderPairs(String raw) {
  if (raw.trim().isEmpty || containsControlCharacters(raw)) {
    throw const ValidationError('Invalid cookie header value.');
  }
  final pairs = <String, String>{};
  for (final part in raw.split(';')) {
    final trimmed = part.trim();
    if (trimmed.isEmpty) continue;
    final separator = trimmed.indexOf('=');
    if (separator <= 0) {
      throw ValidationError('Malformed cookie header pair: "$trimmed".');
    }
    final name = trimmed.substring(0, separator).trim();
    final value = trimmed.substring(separator + 1).trim();
    if (name.isEmpty || !_httpTokenPattern.hasMatch(name)) {
      throw ValidationError('Invalid cookie name: "$name".');
    }
    if (containsControlCharacters(value)) {
      throw const ValidationError('Cookie value contains control characters.');
    }
    pairs[name] = value;
  }
  if (pairs.isEmpty) {
    throw const ValidationError(
      'Cookie header must contain at least one pair.',
    );
  }
  return pairs;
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

  /// Injection target: `'query'`, `'header'`, `'cookie'`, or `'cookie_header'`.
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
      case 'cookie_header':
        if (name.toLowerCase() != 'cookie') {
          throw ValidationError(
            'Invalid cookie_header injection name: "$name" (must be "cookie").',
          );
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

/// Typed schema for a credential input field declared by `manifest.auth.login`.
final class MetadataAuthFieldSpec {
  const MetadataAuthFieldSpec({
    required this.key,
    required this.label,
    this.type = 'text',
    this.required = true,
    this.description,
  });

  factory MetadataAuthFieldSpec.fromJson(Map<String, Object?> json) {
    final key = _requireString(json, 'key');
    final label = _requireString(json, 'label');
    final type = _optionalString(json, 'type') ?? 'text';
    final rawRequired = json['required'];
    if (rawRequired != null && rawRequired is! bool) {
      throw ValidationError(
        'Auth field "$key" required flag must be a boolean.',
      );
    }
    final description = _optionalString(json, 'description');
    final field = MetadataAuthFieldSpec(
      key: key,
      label: label,
      type: type,
      required: rawRequired as bool? ?? true,
      description: description,
    );
    field.validate();
    return field;
  }

  final String key;
  final String label;
  final String type;
  final bool required;
  final String? description;

  void validate() {
    if (!_settingKeyPattern.hasMatch(key)) {
      throw ValidationError('Invalid auth field key: "$key".');
    }
    if (label.trim().isEmpty || containsControlCharacters(label)) {
      throw ValidationError('Auth field "$key" must have a valid label.');
    }
    if (!_validAuthFieldTypes.contains(type)) {
      throw ValidationError(
        'Auth field "$key" type must be "text" or "secret" (got "$type").',
      );
    }
    if (description != null && containsControlCharacters(description!)) {
      throw ValidationError(
        'Auth field "$key" description must not contain control characters.',
      );
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'key': key,
    'label': label,
    'type': type,
    'required': required,
    if (description != null) 'description': description,
  };
}

/// Typed contract describing an interactive credential-to-cookie login flow
/// executed by Dart on behalf of a metadata extension without passing raw
/// credentials or session cookies into JavaScript.
final class MetadataAuthLoginSpec {
  MetadataAuthLoginSpec({
    required this.label,
    this.description,
    this.operation = 'login',
    required List<MetadataAuthFieldSpec> fields,
    required this.sessionCookieSettingKey,
    required List<String> sessionHosts,
  }) : fields = List<MetadataAuthFieldSpec>.unmodifiable(fields),
       sessionHosts = List<String>.unmodifiable(
         _deduplicateHosts(sessionHosts, field: 'auth.login.sessionHosts'),
       ) {
    validate();
  }

  factory MetadataAuthLoginSpec.fromJson(Map<String, Object?> json) {
    final label = _requireString(json, 'label');
    final description = _optionalString(json, 'description');
    final operation = _optionalString(json, 'operation') ?? 'login';
    final fields = _parseObjectList(
      json['fields'],
      field: 'auth.login.fields',
      parse: MetadataAuthFieldSpec.fromJson,
    );
    final sessionCookieSettingKey = _requireString(
      json,
      'sessionCookieSettingKey',
    );
    final sessionHosts = _parseStrictHostList(
      json['sessionHosts'],
      field: 'auth.login.sessionHosts',
    );
    return MetadataAuthLoginSpec(
      label: label,
      description: description,
      operation: operation,
      fields: fields,
      sessionCookieSettingKey: sessionCookieSettingKey,
      sessionHosts: sessionHosts,
    );
  }

  final String label;
  final String? description;
  final String operation;
  final List<MetadataAuthFieldSpec> fields;
  final String sessionCookieSettingKey;
  final List<String> sessionHosts;

  void validate({
    Set<String>? allowedManifestHosts,
    Map<String, MetadataSettingField>? settingsByKey,
  }) {
    if (label.trim().isEmpty || containsControlCharacters(label)) {
      throw const ValidationError('auth.login.label must be non-empty.');
    }
    if (description != null && containsControlCharacters(description!)) {
      throw const ValidationError(
        'auth.login.description must not contain control characters.',
      );
    }
    if (!_railIdPattern.hasMatch(operation)) {
      throw ValidationError('Invalid auth.login.operation: "$operation".');
    }
    if (fields.isEmpty) {
      throw const ValidationError('auth.login.fields must not be empty.');
    }
    final seenFieldKeys = <String>{};
    for (final field in fields) {
      field.validate();
      if (!seenFieldKeys.add(field.key)) {
        throw ValidationError('Duplicate auth field key "${field.key}".');
      }
    }
    if (!_settingKeyPattern.hasMatch(sessionCookieSettingKey)) {
      throw ValidationError(
        'Invalid auth.login.sessionCookieSettingKey: "$sessionCookieSettingKey".',
      );
    }
    if (sessionHosts.isEmpty) {
      throw const ValidationError('auth.login.sessionHosts must not be empty.');
    }
    for (final host in sessionHosts) {
      validateMetadataHostname(host, field: 'auth.login.sessionHosts');
      if (allowedManifestHosts != null &&
          !allowedManifestHosts.contains(host)) {
        throw ValidationError(
          'auth.login.sessionHosts entry "$host" must be declared in manifest.hosts.',
        );
      }
    }
    if (settingsByKey != null) {
      final target = settingsByKey[sessionCookieSettingKey];
      if (target == null) {
        throw ValidationError(
          'auth.login.sessionCookieSettingKey "$sessionCookieSettingKey" '
          'must match a declared setting.',
        );
      }
      if (!target.secret || target.inject?.kind != 'cookie_header') {
        throw ValidationError(
          'auth.login.sessionCookieSettingKey "$sessionCookieSettingKey" '
          'must be a secret setting injected via cookie_header.',
        );
      }
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'label': label,
    if (description != null) 'description': description,
    'operation': operation,
    'fields': fields.map((field) => field.toJson()).toList(growable: false),
    'sessionCookieSettingKey': sessionCookieSettingKey,
    'sessionHosts': List<String>.unmodifiable(sessionHosts),
  };
}

/// Result returned by [MetadataExtensionHost.invokeLogin].
final class MetadataLoginResult {
  const MetadataLoginResult({
    required this.ok,
    this.challenge = false,
    this.message,
    this.cookieHeader,
    this.accountLabel,
  });

  final bool ok;
  final bool challenge;
  final String? message;
  final String? cookieHeader;
  final String? accountLabel;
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
    this.jpProxyPolicy = 'never',
    List<String> languages = const <String>[],
    List<MetadataRailDefinition> rails = const <MetadataRailDefinition>[],
    List<MetadataSettingField> settings = const <MetadataSettingField>[],
    this.authLogin,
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
    if (!_validJpProxyPolicies.contains(jpProxyPolicy)) {
      throw ValidationError(
        'Manifest jpProxyPolicy must be "never", "preferred", or "always" '
        '(got "$jpProxyPolicy").',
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
    final settingsByKey = <String, MetadataSettingField>{};
    for (final field in this.settings) {
      field.validate(allowedManifestHosts: allowedHostSet);
      if (settingsByKey.containsKey(field.key)) {
        throw ValidationError('Duplicate setting key "${field.key}".');
      }
      settingsByKey[field.key] = field;
    }
    authLogin?.validate(
      allowedManifestHosts: allowedHostSet,
      settingsByKey: settingsByKey,
    );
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
    final jpProxyPolicy = _optionalString(json, 'jpProxyPolicy') ?? 'never';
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
    MetadataAuthLoginSpec? authLogin;
    final rawAuth = json['auth'];
    if (rawAuth != null) {
      if (rawAuth is! Map<String, Object?>) {
        throw const ValidationError('Manifest field "auth" must be an object.');
      }
      final rawLogin = rawAuth['login'];
      if (rawLogin != null) {
        if (rawLogin is! Map<String, Object?>) {
          throw const ValidationError(
            'Manifest field "auth.login" must be an object.',
          );
        }
        authLogin = MetadataAuthLoginSpec.fromJson(rawLogin);
      }
    }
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
      jpProxyPolicy: jpProxyPolicy,
      languages: languages,
      rails: rails,
      settings: settings,
      authLogin: authLogin,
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
  final String jpProxyPolicy;
  final List<String> languages;
  final List<MetadataRailDefinition> rails;
  final List<MetadataSettingField> settings;
  final MetadataAuthLoginSpec? authLogin;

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
    'jpProxyPolicy': jpProxyPolicy,
    'languages': languages,
    'rails': rails.map((rail) => rail.toJson()).toList(growable: false),
    'settings': settings.map((field) => field.toJson()).toList(growable: false),
    if (authLogin != null)
      'auth': <String, Object?>{'login': authLogin!.toJson()},
  };
}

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
  }) : _pool = pool ?? _sharedPool,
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
              if (pairValue.length >= _minIndividualCookieSecretLength) {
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

  static final ProviderPool _sharedPool = ProviderPool();

  /// Closes the default shared isolate pool used when no custom [ProviderPool]
  /// is supplied.
  static void closeSharedPool() => _sharedPool.close();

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
  final List<
    ({
      String key,
      MetadataCredentialInjection injection,
      String value,
      Map<String, String>? cookiePairs,
    })
  >
  _injections =
      <
        ({
          String key,
          MetadataCredentialInjection injection,
          String value,
          Map<String, String>? cookiePairs,
        })
      >[];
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
      request: _executeRequest,
    );
  }

  /// Executes the extension's `manifest.auth.login` flow in an isolated
  /// cookie jar without ever passing raw credential values or `Set-Cookie`
  /// headers into JavaScript.
  Future<MetadataLoginResult> invokeLogin({
    required Map<String, String> credentials,
    int maxRedirects = 5,
  }) async {
    final loginSpec = manifest.authLogin;
    if (loginSpec == null) {
      throw ValidationError('Extension "$id" does not declare auth.login.');
    }
    if (maxRedirects < 0) {
      throw ArgumentError.value(maxRedirects, 'maxRedirects', 'Must be >= 0.');
    }

    final presentFieldKeys = <String>[];
    final loginSecrets = <String>[];
    final resolvedCredentials = <String, String>{};
    for (final field in loginSpec.fields) {
      final value = credentials[field.key];
      if (value == null || value.isEmpty) {
        if (field.required) {
          throw ValidationError('Missing required login field "${field.key}".');
        }
        continue;
      }
      if (containsControlCharacters(value)) {
        throw ValidationError(
          'Login field "${field.key}" contains invalid control characters.',
        );
      }
      if (field.type == 'text' && value.trim().isEmpty) {
        if (field.required) {
          throw ValidationError('Missing required login field "${field.key}".');
        }
        continue;
      }
      resolvedCredentials[field.key] = value;
      presentFieldKeys.add(field.key);
      if (field.type == 'secret') {
        loginSecrets.add(value);
        _redactor?.register(value);
      }
    }

    final allSecrets = <String>[..._secretValues, ...loginSecrets];
    final jar = ExtensionCookieJar(allowedHosts: _allowedHosts);
    final input = <String, Object?>{
      if (_publicSettings.isNotEmpty)
        'settings': Map<String, Object?>.of(_publicSettings),
      'authFields': presentFieldKeys,
    };

    final result = await _pool.invoke(
      id,
      script,
      loginSpec.operation,
      input,
      request: (plan) => _executeLoginRequest(
        plan,
        jar: jar,
        credentials: resolvedCredentials,
        allSecrets: allSecrets,
        skipSettingKey: loginSpec.sessionCookieSettingKey,
        maxRedirects: maxRedirects,
      ),
    );

    if (result['ok'] == true) {
      final collected = <String, String>{};
      for (final host in loginSpec.sessionHosts) {
        collected.addAll(jar.cookiesForHost(host, isHttps: true));
      }
      if (collected.isEmpty) {
        return const MetadataLoginResult(
          ok: false,
          message: 'Sign-in did not yield any session cookies.',
        );
      }
      final sortedKeys = collected.keys.toList()..sort();
      final ordered = <String, String>{
        for (final key in sortedKeys) key: collected[key]!,
      };
      final header = _formatCookiePairs(ordered);
      _redactor?.register(header);
      for (final value in ordered.values) {
        if (value.length >= _minIndividualCookieSecretLength) {
          _redactor?.register(value);
        }
      }
      final rawLabel = result['accountLabel'];
      final accountLabel =
          rawLabel is String &&
              rawLabel.trim().isNotEmpty &&
              !containsControlCharacters(rawLabel)
          ? rawLabel.trim()
          : null;
      return MetadataLoginResult(
        ok: true,
        cookieHeader: header,
        accountLabel: accountLabel,
      );
    }

    final rawMessage = result['message'];
    final message = rawMessage is String && rawMessage.trim().isNotEmpty
        ? rawMessage.trim()
        : 'Sign-in failed.';
    return MetadataLoginResult(
      ok: false,
      challenge: result['challenge'] == true,
      message: message,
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

    final http.StreamedResponse streamed;
    try {
      await HostPacer.shared.wait(request.url);
      streamed = await _activeClient.send(request);
    } on DomainError {
      rethrow;
    } catch (_) {
      throw UpstreamError('$id request failed.');
    }

    final response = await _readAndValidateResponse(
      streamed,
      maxResponseBytes: maxResponseBytes,
      secrets: _secretValues,
      extensionId: id,
    );
    final location = _sanitizeLocationHeader(
      streamed.headers['location'],
      url,
      _secretValues,
    );

    return <String, Object?>{
      'status': streamed.statusCode,
      'body': response.body,
      'contentType': response.contentType,
      'location': ?location,
    };
  }

  Future<Map<String, Object?>> _executeLoginRequest(
    Map<String, Object?> plan, {
    required ExtensionCookieJar jar,
    required Map<String, String> credentials,
    required List<String> allSecrets,
    required String skipSettingKey,
    required int maxRedirects,
  }) async {
    final host = _resolveAndValidateHost(plan['host']);
    final rawForm = plan['form'];
    final rawBody = plan['body'];
    if (rawForm != null && rawBody != null) {
      throw const ValidationError(
        'Login request cannot specify both form and body.',
      );
    }
    final method = _resolveAndValidateMethod(
      plan['method'],
      rawForm ?? rawBody,
    );
    final path = _validateRequestPath(plan['path']);
    final query = _parseValidatedStringMap(plan['query'], field: 'query');
    final baseHeaders = _parseValidatedHeaders(plan['headers']);
    final jsCookies = _parseExistingCookieHeader(_popCookieHeader(baseHeaders));
    final followRedirects = plan['followRedirects'] == true;

    String? requestBody;
    if (rawForm != null) {
      if (method == 'GET') {
        throw const ForbiddenError('GET requests cannot include a body.');
      }
      if (rawForm is! Map) {
        throw const ValidationError('Login request form must be an object.');
      }
      final encodedPairs = <String>[];
      for (final entry in rawForm.entries) {
        final key = entry.key;
        if (key is! String || key.isEmpty || containsControlCharacters(key)) {
          throw const ValidationError('Invalid login form field name.');
        }
        final value = _resolveFormValue(entry.value, credentials);
        encodedPairs.add(
          '${Uri.encodeQueryComponent(key)}=${Uri.encodeQueryComponent(value)}',
        );
      }
      requestBody = encodedPairs.join('&');
      _setHeaderIfAbsent(
        baseHeaders,
        'content-type',
        'application/x-www-form-urlencoded',
      );
    } else if (rawBody != null) {
      if (method == 'GET') {
        throw const ForbiddenError('GET requests cannot include a body.');
      }
      if (rawBody is String) {
        requestBody = rawBody;
        _setHeaderIfAbsent(
          baseHeaders,
          'content-type',
          'text/plain; charset=utf-8',
        );
      } else {
        final substituted = _substituteAuthFields(rawBody, credentials);
        requestBody = jsonEncode(substituted);
        _setHeaderIfAbsent(baseHeaders, 'content-type', 'application/json');
      }
    }

    _setHeaderIfAbsent(
      baseHeaders,
      'accept',
      'application/json, text/html, text/plain;q=0.9, */*;q=0.1',
    );

    var currentUri = Uri.https(host, path, query.isEmpty ? null : query);
    var currentMethod = method;
    var currentBody = requestBody;
    var dropContentType = false;
    var crossedHost = false;
    late http.StreamedResponse finalStreamed;

    for (var hop = 0; ; hop++) {
      final hopHeaders = Map<String, String>.of(baseHeaders);
      if (dropContentType) {
        hopHeaders.removeWhere((key, _) => key.toLowerCase() == 'content-type');
      }
      if (hop > 0 && crossedHost) {
        hopHeaders.removeWhere((key, _) {
          final lower = key.toLowerCase();
          return lower == 'authorization' || lower == 'proxy-authorization';
        });
      }
      final currentHost = currentUri.host.toLowerCase();
      final hopQuery = hop == 0
          ? Map<String, String>.of(query)
          : <String, String>{};
      _applyScopedInjections(
        currentHost,
        hopQuery,
        hopHeaders,
        skipSettingKey: skipSettingKey,
      );

      final injectedCookies = _parseExistingCookieHeader(
        _popCookieHeader(hopHeaders),
      );
      final mergedCookies = <String, String>{
        if (!(hop > 0 && crossedHost)) ...jsCookies,
        ...injectedCookies,
        ...jar.cookiesForHost(currentHost, isHttps: true),
      };
      if (mergedCookies.isNotEmpty) {
        hopHeaders['cookie'] = _formatCookiePairs(mergedCookies);
      }

      final Uri hopUri;
      if (hop == 0) {
        hopUri = Uri.https(
          currentHost,
          path,
          hopQuery.isEmpty ? null : hopQuery,
        );
      } else if (hopQuery.isNotEmpty) {
        final mergedQuery = <String, List<String>>{
          ...currentUri.queryParametersAll,
          for (final entry in hopQuery.entries)
            entry.key: <String>[entry.value],
        };
        hopUri = currentUri.replace(queryParameters: mergedQuery);
      } else {
        hopUri = currentUri;
      }
      final request = http.Request(currentMethod, hopUri)
        ..followRedirects = false;
      request.headers.addAll(hopHeaders);
      if (currentBody != null) {
        request.body = currentBody;
      }

      final http.StreamedResponse streamed;
      try {
        await HostPacer.shared.wait(hopUri);
        streamed = await _activeClient.send(request);
      } on DomainError {
        rethrow;
      } catch (_) {
        throw UpstreamError('$id request failed.');
      }

      final setCookies = _extractSetCookieHeaders(streamed);
      if (setCookies.isNotEmpty) {
        jar.recordSetCookies(currentHost, setCookies);
      }

      final rawLocation = streamed.headers['location'];
      final isRedirect =
          _redirectStatusCodes.contains('${streamed.statusCode}') &&
          rawLocation != null &&
          rawLocation.isNotEmpty;
      if (followRedirects && isRedirect && hop < maxRedirects) {
        final nextUri = _resolveAllowedRedirectUri(
          hopUri,
          rawLocation,
          _allowedHosts,
        );
        if (nextUri != null) {
          final isCrossHost =
              nextUri.host.toLowerCase() != hopUri.host.toLowerCase();
          if (isCrossHost &&
              currentBody != null &&
              (streamed.statusCode == 307 || streamed.statusCode == 308)) {
            currentUri = hopUri;
            finalStreamed = streamed;
            break;
          }
          final subscription = streamed.stream.listen((_) {});
          await subscription.cancel();
          if (isCrossHost) {
            crossedHost = true;
          }
          currentUri = nextUri;
          if (streamed.statusCode == 301 ||
              streamed.statusCode == 302 ||
              streamed.statusCode == 303) {
            currentMethod = 'GET';
            currentBody = null;
            dropContentType = true;
          }
          continue;
        }
      }

      currentUri = hopUri;
      finalStreamed = streamed;
      break;
    }

    final response = await _readAndValidateResponse(
      finalStreamed,
      maxResponseBytes: maxResponseBytes,
      secrets: allSecrets,
      extensionId: id,
    );
    final safeLocation = _sanitizeLocationHeader(
      finalStreamed.headers['location'],
      currentUri,
      allSecrets,
    );
    final safeFinalUrl = _sanitizeUrlForJs(currentUri, allSecrets);
    final cfMitigated = _sanitizeCfMitigated(
      finalStreamed.headers['cf-mitigated'],
    );
    final cookieNames = jar
        .cookiesForHost(currentUri.host.toLowerCase(), isHttps: true)
        .keys
        .toList(growable: false);

    return <String, Object?>{
      'status': finalStreamed.statusCode,
      'body': response.body,
      'contentType': response.contentType,
      'location': ?safeLocation,
      'finalUrl': ?safeFinalUrl,
      'cfMitigated': ?cfMitigated,
      'cookieNames': cookieNames,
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
    Map<String, String> headers, {
    String? skipSettingKey,
  }) {
    for (final entry in _injections) {
      if (skipSettingKey != null && entry.key == skipSettingKey) {
        continue;
      }
      final injection = entry.injection;
      final value = entry.value;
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
          final merged = <String, String>{
            ..._parseExistingCookieHeader(_popCookieHeader(headers)),
            injection.name: value,
          };
          headers['cookie'] = _formatCookiePairs(merged);
        case 'cookie_header':
          final pairs = entry.cookiePairs ?? parseCookieHeaderPairs(value);
          final merged = <String, String>{
            ..._parseExistingCookieHeader(_popCookieHeader(headers)),
            ...pairs,
          };
          headers['cookie'] = _formatCookiePairs(merged);
      }
    }
  }
}

String? _popCookieHeader(Map<String, String> headers) {
  String? existing;
  headers.removeWhere((key, value) {
    if (key.toLowerCase() == 'cookie') {
      existing = value;
      return true;
    }
    return false;
  });
  return existing;
}

Map<String, String> _parseExistingCookieHeader(String? rawCookie) {
  final result = <String, String>{};
  if (rawCookie == null || rawCookie.trim().isEmpty) {
    return result;
  }
  for (final part in rawCookie.split(';')) {
    final trimmed = part.trim();
    if (trimmed.isEmpty) continue;
    final separator = trimmed.indexOf('=');
    if (separator <= 0) continue;
    final name = trimmed.substring(0, separator).trim();
    final value = trimmed.substring(separator + 1).trim();
    if (name.isEmpty || !_httpTokenPattern.hasMatch(name)) continue;
    result[name] = value;
  }
  return result;
}

String _formatCookiePairs(Map<String, String> pairs) =>
    pairs.entries.map((entry) => '${entry.key}=${entry.value}').join('; ');

String _resolveFormValue(Object? raw, Map<String, String> credentials) {
  if (raw is Map) {
    final fieldKey = _extractAuthFieldKey(raw);
    final secret = credentials[fieldKey];
    if (secret == null) {
      throw ValidationError('Unknown or missing auth field "$fieldKey".');
    }
    return secret;
  }
  if (raw == null || raw is List) {
    throw const ValidationError(
      'Login form values must be scalar or \$authField.',
    );
  }
  final text = raw.toString();
  if (containsControlCharacters(text)) {
    throw const ValidationError(
      'Login form value contains control characters.',
    );
  }
  return text;
}

Object? _substituteAuthFields(Object? value, Map<String, String> credentials) {
  if (value is Map) {
    if (value.length == 1 && value.containsKey(r'$authField')) {
      final fieldKey = _extractAuthFieldKey(value);
      final secret = credentials[fieldKey];
      if (secret == null) {
        throw ValidationError('Unknown or missing auth field "$fieldKey".');
      }
      return secret;
    }
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const ValidationError('Login body object keys must be strings.');
      }
      result[key] = _substituteAuthFields(entry.value, credentials);
    }
    return result;
  }
  if (value is List) {
    return value
        .map((item) => _substituteAuthFields(item, credentials))
        .toList(growable: false);
  }
  return value;
}

String _extractAuthFieldKey(Map<Object?, Object?> placeholder) {
  if (placeholder.length != 1 || !placeholder.containsKey(r'$authField')) {
    throw const ValidationError(
      'Only {\$authField: "<key>"} objects are allowed in login payloads.',
    );
  }
  final fieldKey = placeholder[r'$authField'];
  if (fieldKey is! String || fieldKey.isEmpty) {
    throw const ValidationError(r'$authField must be a non-empty string.');
  }
  return fieldKey;
}

List<String> _extractSetCookieHeaders(http.StreamedResponse streamed) {
  if (streamed is MultiHeaderStreamedResponse) {
    final rawValues = streamed.rawHeaders['set-cookie'];
    if (rawValues != null && rawValues.isNotEmpty) {
      return rawValues;
    }
  }
  final split = streamed.headersSplitValues['set-cookie'];
  if (split != null && split.isNotEmpty) {
    return split;
  }
  final single = streamed.headers['set-cookie'];
  if (single != null && single.isNotEmpty) {
    return <String>[single];
  }
  return const <String>[];
}

Uri? _resolveAllowedRedirectUri(
  Uri baseUri,
  String rawLocation,
  Set<String> allowedHosts,
) {
  if (containsControlCharacters(rawLocation) || rawLocation.contains(r'\')) {
    return null;
  }
  final Uri resolved;
  try {
    resolved = baseUri.resolve(rawLocation);
  } on FormatException {
    return null;
  }
  if (resolved.scheme.toLowerCase() != 'https' ||
      resolved.userInfo.isNotEmpty ||
      (resolved.hasPort && resolved.port != 443) ||
      containsControlCharacters(resolved.toString())) {
    return null;
  }
  final lowerHost = resolved.host.toLowerCase();
  if (!allowedHosts.contains(lowerHost)) {
    return null;
  }
  return resolved.replace(scheme: 'https', host: lowerHost);
}

String? _sanitizeUrlForJs(Uri uri, List<String> secrets) {
  final scheme = uri.scheme.toLowerCase();
  if ((scheme != 'http' && scheme != 'https') || uri.host.isEmpty) {
    return null;
  }
  final sanitized = Uri(
    scheme: scheme,
    host: uri.host.toLowerCase(),
    path: uri.path,
  ).toString();
  for (final secret in secrets) {
    if (_containsSecret(sanitized, secret)) {
      return null;
    }
  }
  return sanitized;
}

String? _sanitizeLocationHeader(
  String? rawLocation,
  Uri baseUri,
  List<String> secrets,
) {
  if (rawLocation == null ||
      rawLocation.isEmpty ||
      containsControlCharacters(rawLocation) ||
      rawLocation.contains(r'\')) {
    return null;
  }
  final Uri resolved;
  try {
    resolved = baseUri.resolve(rawLocation);
  } on FormatException {
    return null;
  }
  return _sanitizeUrlForJs(resolved, secrets);
}

String? _sanitizeCfMitigated(String? rawValue) {
  if (rawValue == null) return null;
  final trimmed = rawValue.trim();
  if (trimmed.isEmpty || containsControlCharacters(trimmed)) {
    return null;
  }
  return trimmed;
}

Future<({String body, String contentType})> _readAndValidateResponse(
  http.StreamedResponse streamed, {
  required int maxResponseBytes,
  required List<String> secrets,
  required String extensionId,
}) async {
  final contentType = _normalizeContentType(streamed.headers['content-type']);
  if (!_isSupportedTextContentType(contentType)) {
    final subscription = streamed.stream.listen((_) {});
    await subscription.cancel();
    throw UpstreamError('$extensionId returned unsupported content type.');
  }

  final bytes = await _readBoundedResponseBody(
    streamed,
    maxResponseBytes: maxResponseBytes,
  );
  final String raw;
  try {
    raw = utf8.decode(bytes);
  } on FormatException {
    throw UpstreamError('$extensionId returned invalid UTF-8 response.');
  }

  for (final secret in secrets) {
    if (_containsSecret(raw, secret)) {
      throw const UpstreamError('Unexpected credential in response.');
    }
  }

  return (body: raw, contentType: contentType);
}

Future<List<int>> _readBoundedResponseBody(
  http.StreamedResponse streamed, {
  required int maxResponseBytes,
}) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in streamed.stream) {
    if (builder.length + chunk.length > maxResponseBytes) {
      throw UpstreamError(
        'Response exceeded maximum allowed size of $maxResponseBytes bytes.',
      );
    }
    builder.add(chunk);
  }
  return builder.takeBytes();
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
