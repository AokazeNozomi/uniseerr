import 'package:uniseerr_core/uniseerr_core.dart';

import 'cookie_header.dart';

final RegExp _manifestIdPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
final RegExp _railIdPattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$');
final RegExp _settingKeyPattern = RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]{0,63}$');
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
const Set<String> _validSettingTypes = <String>{
  'text',
  'string',
  'secret',
  'boolean',
  'number',
  'select',
};
const Set<String> _forbiddenInjectionHeaders = <String>{
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
  'proxy-authorization',
  'cookie',
};

/// Returns `true` when [name] is a safe HTTP query parameter name free of
/// whitespace, control characters, and query/fragment delimiters.
bool isValidQueryParameterName(String name) =>
    name.isNotEmpty &&
    !containsControlCharacters(name) &&
    !_whitespacePattern.hasMatch(name) &&
    !name.contains('&') &&
    !name.contains('=') &&
    !name.contains('#') &&
    !name.contains('?');

/// Validates that [host] is a strict lowercase public hostname suitable for
/// metadata extension `hosts`, `covers`, or `inject.hosts`.
///
/// Delegates reserved internal suffix (`localhost`, `.local`, `.internal`,
/// `.home.arpa`, `.lan`, `.localdomain`), single-label, and IP-literal
/// checks to [isValidPublicDomainName] from `uniseerr_core`.
String validateMetadataHostname(String host, {String field = 'host'}) {
  if (host.isEmpty ||
      host != host.trim() ||
      host != host.toLowerCase() ||
      containsControlCharacters(host) ||
      _whitespacePattern.hasMatch(host) ||
      !isValidPublicDomainName(host)) {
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
        if (!isValidQueryParameterName(name)) {
          throw ValidationError('Invalid query injection name: "$name".');
        }
      case 'header':
        if (!isValidHttpToken(name) ||
            _forbiddenInjectionHeaders.contains(name.toLowerCase())) {
          throw ValidationError('Invalid header injection name: "$name".');
        }
      case 'cookie':
        if (!isValidHttpToken(name)) {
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

/// Result returned by `MetadataExtensionHost.invokeLogin`.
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
