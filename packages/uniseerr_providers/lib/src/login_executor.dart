import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

import 'cookie_header.dart';
import 'manifest.dart';
import 'provider_pool.dart';
import 'request_transport.dart';

const Set<String> _redirectStatusCodes = <String>{
  '301',
  '302',
  '303',
  '307',
  '308',
};

/// Executes a metadata extension's `manifest.auth.login` flow inside [pool]
/// with an isolated [ExtensionCookieJar], keeping raw credentials and
/// `Set-Cookie` values strictly on the Dart side of the QuickJS boundary.
Future<MetadataLoginResult> executeMetadataLogin({
  required String id,
  required String script,
  required MetadataExtensionManifest manifest,
  required ProviderPool pool,
  required http.Client client,
  required Set<String> allowedHosts,
  required Map<String, Object?> publicSettings,
  required List<ResolvedCredentialInjection> injections,
  required List<String> secretValues,
  required int maxResponseBytes,
  required Map<String, String> credentials,
  SecretRedactor? redactor,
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
      redactor?.register(value);
    }
  }

  final allSecrets = <String>[...secretValues, ...loginSecrets];
  final jar = ExtensionCookieJar(allowedHosts: allowedHosts);
  final input = <String, Object?>{
    if (publicSettings.isNotEmpty)
      'settings': Map<String, Object?>.of(publicSettings),
    'authFields': presentFieldKeys,
  };

  final result = await pool.invoke(
    id,
    script,
    loginSpec.operation,
    input,
    request: (plan) => _executeLoginRequest(
      extensionId: id,
      plan: plan,
      client: client,
      allowedHosts: allowedHosts,
      manifestHosts: manifest.hosts,
      injections: injections,
      jar: jar,
      credentials: resolvedCredentials,
      allSecrets: allSecrets,
      maxResponseBytes: maxResponseBytes,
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
    final header = formatCookiePairs(ordered);
    redactor?.register(header);
    for (final value in ordered.values) {
      if (value.length >= minIndividualCookieSecretLength) {
        redactor?.register(value);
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

Future<Map<String, Object?>> _executeLoginRequest({
  required String extensionId,
  required Map<String, Object?> plan,
  required http.Client client,
  required Set<String> allowedHosts,
  required List<String> manifestHosts,
  required List<ResolvedCredentialInjection> injections,
  required ExtensionCookieJar jar,
  required Map<String, String> credentials,
  required List<String> allSecrets,
  required int maxResponseBytes,
  required String skipSettingKey,
  required int maxRedirects,
}) async {
  final host = resolveAndValidateHost(plan['host'], allowedHosts);
  final rawForm = plan['form'];
  final rawBody = plan['body'];
  if (rawForm != null && rawBody != null) {
    throw const ValidationError(
      'Login request cannot specify both form and body.',
    );
  }
  final method = resolveAndValidateMethod(plan['method'], rawForm ?? rawBody);
  final path = validateRequestPath(plan['path']);
  final query = parseValidatedStringMap(plan['query'], field: 'query');
  final baseHeaders = parseValidatedHeaders(plan['headers']);
  final rawJsCookie = popCookieHeader(baseHeaders);
  final jsCookies = rawJsCookie == null
      ? <String, String>{}
      : parseCookieHeaderPairs(rawJsCookie, strict: false);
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
    setHeaderIfAbsent(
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
      setHeaderIfAbsent(
        baseHeaders,
        'content-type',
        'text/plain; charset=utf-8',
      );
    } else {
      final substituted = _substituteAuthFields(rawBody, credentials);
      requestBody = jsonEncode(substituted);
      setHeaderIfAbsent(baseHeaders, 'content-type', 'application/json');
    }
  }

  setHeaderIfAbsent(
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
    applyScopedInjections(
      host: currentHost,
      query: hopQuery,
      headers: hopHeaders,
      manifestHosts: manifestHosts,
      injections: injections,
      skipSettingKey: skipSettingKey,
    );

    final rawInjectedCookie = popCookieHeader(hopHeaders);
    final injectedCookies = rawInjectedCookie == null
        ? <String, String>{}
        : parseCookieHeaderPairs(rawInjectedCookie, strict: false);
    final mergedCookies = <String, String>{
      if (!(hop > 0 && crossedHost)) ...jsCookies,
      ...injectedCookies,
      ...jar.cookiesForHost(currentHost, isHttps: true),
    };
    if (mergedCookies.isNotEmpty) {
      hopHeaders['cookie'] = formatCookiePairs(mergedCookies);
    }

    final Uri hopUri;
    if (hop == 0) {
      hopUri = Uri.https(currentHost, path, hopQuery.isEmpty ? null : hopQuery);
    } else if (hopQuery.isNotEmpty) {
      final mergedQuery = <String, List<String>>{
        ...currentUri.queryParametersAll,
        for (final entry in hopQuery.entries) entry.key: <String>[entry.value],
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

    final streamed = await sendExtensionRequest(
      extensionId: extensionId,
      client: client,
      request: request,
    );

    final setCookies = extractSetCookieHeaders(streamed);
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
        allowedHosts,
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
        await cancelResponseStream(streamed);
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

  final response = await readAndValidateResponse(
    finalStreamed,
    maxResponseBytes: maxResponseBytes,
    secrets: allSecrets,
    extensionId: extensionId,
  );
  final safeLocation = sanitizeLocationHeader(
    finalStreamed.headers['location'],
    currentUri,
    allSecrets,
  );
  final safeFinalUrl = sanitizeUrlForJs(currentUri, allSecrets);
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

String? _sanitizeCfMitigated(String? rawValue) {
  if (rawValue == null) return null;
  final trimmed = rawValue.trim();
  if (trimmed.isEmpty || containsControlCharacters(trimmed)) {
    return null;
  }
  return trimmed;
}
