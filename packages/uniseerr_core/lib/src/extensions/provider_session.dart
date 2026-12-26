import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;

import '../errors/domain_errors.dart';
import '../files/archive_extractor.dart';
import '../files/path_safety.dart';
import '../security/host_pacer.dart';
import '../security/public_http_client.dart';
import '../security/secret_redactor.dart';
import '../security/url_policy.dart';
import 'cookies.dart';
import 'original_download.dart';
import 'provider.dart';
import 'python_host.dart';
import 'session_receiver.dart';

/// Only distribution extensions declaring a cookie domain can use this host.
/// Supports host-mediated JavaScript providers and library-transport Python
/// providers without exposing submitted credentials, response headers, or file
/// paths to JavaScript extensions.
final class ProviderSession {
  ProviderSession({
    required this.cookiesDirectory,
    required this.secretRedactor,
    this.httpClient,
    this.clock,
  });
  final Directory cookiesDirectory;
  final SecretRedactor secretRedactor;
  final http.Client? httpClient;
  final DateTime Function()? clock;
  final _receivers = <String, SessionReceiver>{};

  ProviderCookieStore store(int userId, String providerId) {
    if (userId <= 0 ||
        !RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(providerId)) {
      throw const ValidationError('Invalid session identity.');
    }
    return ProviderCookieStore(
      File(resolvePathWithinRoot(cookiesDirectory, '$providerId-$userId.json')),
      clock: clock,
    );
  }

  Future<Map<String, Object?>> manifest(String id) async {
    final extension = await ProviderExtension.load(id);
    final data = await extension.describe();
    if (data['cookieDomain'] is! String) {
      throw const ForbiddenError('Provider has no session capability.');
    }
    return data;
  }

  Future<int> save(int userId, String id, String input) async {
    final descriptor = await manifest(id);
    if (descriptor['receiveSession'] == true) {
      return _receive(userId, id, descriptor, input);
    }
    if (descriptor['accountUnavailable'] case final String reason) {
      throw ServiceUnavailableError(reason);
    }
    if (descriptor['localSession'] == true) {
      throw const ServiceUnavailableError('Sign in to verify this account.');
    }
    final domain = descriptor['cookieDomain']! as String;
    final cookies = parseCookieHeaderOrNetscapeOrJson(
      input,
      domain: domain,
      clock: clock,
    );
    if (cookies.isEmpty) {
      throw const ValidationError(
        'No valid session cookies for this provider.',
      );
    }
    final target = store(userId, id);
    target.registerWithRedactor(secretRedactor, cookies);
    await target.save(cookies);
    return cookies.length;
  }

  // Keep verified receiver sessions separate from raw cookie imports.
  SessionReceiver _receiver(int userId, String id) {
    final legacy = store(userId, id);
    final file = File(
      resolvePathWithinRoot(
        cookiesDirectory,
        'verified/${path.basename(legacy.file.path)}',
      ),
    );
    final key = file.absolute.path;
    final existing = _receivers[key];
    if (existing != null) return existing;
    if (_receivers.length >= 4096) {
      final now = DateTime.now();
      _receivers.removeWhere((_, entry) => entry.isEvictable(now));
      if (_receivers.length >= 4096) {
        final oldest = _receivers.entries.reduce(
          (a, b) => a.value.lastUsed.isBefore(b.value.lastUsed) ? a : b,
        );
        _receivers.remove(oldest.key);
      }
      if (_receivers.length >= 4096) {
        throw const ServiceUnavailableError('Too many session checks.');
      }
    }
    return _receivers[key] = SessionReceiver(
      ProviderCookieStore(file, clock: clock),
    );
  }

  Future<int> _receive(
    int userId,
    String id,
    AdapterMessage descriptor,
    String input,
  ) async {
    final Object? message;
    try {
      message = jsonDecode(input);
    } on FormatException {
      throw const ValidationError('Expected a verified provider session.');
    }
    if (message is! AdapterMessage ||
        (message['sessionProtocol'] != 'verified-v1' &&
            !(message['sessionProtocol'] == 'originals-v1' &&
                descriptor['downloadProtocol'] == 'originals-v1')) ||
        descriptor['sessionProtocol'] != 'verified-v1' ||
        descriptor['transport'] != 'library' ||
        message['cookies'] is! List ||
        !(descriptor['capabilities'] as List).contains('verifySession')) {
      throw const ValidationError('Expected a verified provider session.');
    }
    final receiver = _receiver(userId, id);
    final revision = message['revision'];
    receiver.check(revision);
    final domain = descriptor['cookieDomain']! as String;
    final originals = message['sessionProtocol'] == 'originals-v1';
    final cookies = parseScopedSession(
      message['cookies']! as List,
      domain,
      downloadDomain: originals
          ? descriptor['downloadDomain']! as String
          : null,
      clock: clock,
    );
    receiver.store.registerWithRedactor(secretRedactor, cookies);
    final hosts = (descriptor['hosts']! as List).cast<String>().toSet();
    final network =
        httpClient ?? PublicHttpClient(httpsOnly: true, allowedHosts: hosts);
    try {
      final result = await PythonHost.invoke(
        await ProviderExtension.directory(),
        id,
        {'operation': 'verifySession', 'input': <String, Object?>{}},
        _Transport(network, hosts, domain, []).libraryPermit,
        privateInput: {
          'cookies': cookies.map((c) => c.toJson()).toList(),
          'originals': originals,
        },
      );
      if (result['verified'] != true) {
        throw const ForbiddenError('Session rejected.');
      }
      await receiver.replace(revision, cookies);
      return cookies.length;
    } finally {
      if (httpClient == null) network.close();
    }
  }

  Future<List<Map<String, Object?>>> items(
    int userId,
    String id,
    String operation, {
    String? query,
    String? externalId,
    int page = 1,
  }) async {
    final result = await invoke(userId, id, operation, {
      'query': query,
      'externalId': externalId,
      'page': page,
    });
    return (result['items']! as List<Object?>).cast<Map<String, Object?>>();
  }

  /// The caller must recheck this guard immediately before publishing the import.
  void Function() publicationGuard(int userId, String id) {
    final receiver = _receiver(userId, id);
    final initial = receiver.generation;
    return () {
      if (receiver.generation != initial) {
        throw const ConflictError('Session changed during fulfillment.');
      }
    };
  }

  Future<List<File>> download(
    int userId,
    String id,
    String externalId,
    Directory destination, {
    Iterable<String> Function(Iterable<String>)? selectPaths,
  }) async {
    final result = await invoke(
      userId,
      id,
      'download',
      {'externalId': externalId},
      destination: destination,
      selectPaths: selectPaths,
    );
    return (result['paths']! as List<String>).map(File.new).toList();
  }

  Future<Map<String, Object?>> invoke(
    int userId,
    String id,
    String operation,
    Map<String, Object?> input, {
    Directory? destination,
    Iterable<String> Function(Iterable<String>)? selectPaths,
  }) async {
    final extension = await ProviderExtension.load(id);
    final descriptor = await extension.describe();
    final domain = descriptor['cookieDomain'];
    if (domain is! String) {
      throw const ForbiddenError('Provider has no session capability.');
    }
    final receiver = descriptor['receiveSession'] == true;
    if (receiver && operation == 'sessionStatus') {
      final current = _receiver(userId, id);
      final status = await current.status();
      if (descriptor['downloadProtocol'] == 'originals-v1') {
        final saved = await current.store.load();
        status['downloadProtocol'] = 'originals-v1';
        status['downloads'] =
            saved.any((c) => c.domain == domain) &&
            saved.any((c) => c.domain == descriptor['downloadDomain']);
      }
      return status;
    }
    if (receiver && operation == 'revokeSession') {
      await _receiver(userId, id).revoke();
      return {'configured': false};
    }
    if (!(descriptor['capabilities']! as List<Object?>).contains(operation)) {
      final reason =
          descriptor[operation == 'download'
              ? 'fulfillmentUnavailable'
              : 'accountUnavailable'];
      if (reason is String) throw ServiceUnavailableError(reason);
      throw const ForbiddenError(
        'Extension does not implement this operation.',
      );
    }
    final hosts = (descriptor['hosts']! as List<Object?>)
        .cast<String>()
        .toSet();
    final public = const {'search', 'browse', 'detail'}.contains(operation);
    final target = public
        ? null
        : receiver
        ? _receiver(userId, id).store
        : store(userId, id);
    final scopedDownload =
        receiver &&
        operation == 'download' &&
        descriptor['downloadProtocol'] == 'originals-v1';
    final guard = scopedDownload ? publicationGuard(userId, id) : null;
    final cookies = (await target?.load() ?? <ProviderCookie>[])
        .where(
          (c) =>
              c.domain == domain ||
              c.domain.endsWith('.$domain') ||
              (scopedDownload && c.domain == descriptor['downloadDomain']),
        )
        .toList();
    if (!public && cookies.isEmpty) {
      throw const UnauthorizedError('No provider session configured.');
    }
    target?.registerWithRedactor(secretRedactor, cookies);
    final transport = _Transport(
      httpClient ??
          PublicHttpClient(
            httpsOnly: true,
            allowedHosts: hosts,
            maxResponseBytes: 8 * 1024 * 1024 * 1024,
          ),
      hosts,
      domain,
      descriptor['transport'] == 'library' ? [] : cookies,
    );
    try {
      if (extension.isPython && descriptor['transport'] != 'library') {
        throw const ServiceUnavailableError(
          'Only library-transport Python providers are supported.',
        );
      }
      if (extension.isPython &&
          (descriptor['localSession'] == true || receiver) &&
          (operation == 'purchases' || operation == 'verifySession')) {
        final result = await PythonHost.invoke(
          await ProviderExtension.directory(),
          id,
          {'operation': operation, 'input': input},
          transport.libraryPermit,
          privateInput: {'cookies': cookies.map((c) => c.toJson()).toList()},
        );
        // A disconnect or a replacement may have finished while the worker
        // was reading multiple pages. Never return the previous library.
        final current = (await target!.load())
            .where((c) => c.domain == domain || c.domain.endsWith('.$domain'))
            .toList();
        if (current.length != cookies.length ||
            !Iterable<int>.generate(cookies.length).every((index) {
              final previous = cookies[index];
              final saved = current[index];
              return previous.name == saved.name &&
                  previous.domain == saved.domain &&
                  previous.path == saved.path &&
                  previous.value == saved.value;
            })) {
          throw const ConflictError(
            'Provider session changed during the request.',
          );
        }
        return result;
      }
      if (scopedDownload) {
        if (destination == null ||
            !cookies.any((c) => c.domain == descriptor['downloadDomain']) ||
            !cookies.any((c) => c.domain == domain)) {
          throw const ForbiddenError(
            'Authorize original downloads in Account.',
          );
        }
        guard!();
        return await OriginalDownload(
          destination,
          guard,
          selectPaths,
        ).run(id, input, cookies, transport.libraryPermit, transport.remaining);
      }
      final implementation = operation == 'download'
          ? await ProviderExtension.load(id, download: true)
          : extension;
      final result = await implementation.invoke(
        operation,
        input,
        request: descriptor['transport'] == 'library'
            ? transport.libraryPermit
            : transport.request,
      );
      if (destination != null) {
        final files = result['files'];
        if (files is! List || files.isEmpty || files.length > 5000) {
          throw const UpstreamError('Invalid provider file plan.');
        }
        final selected = selectPaths
            ?.call(
              files
                  .whereType<Map<String, Object?>>()
                  .map((entry) => entry['path'])
                  .whereType<String>(),
            )
            .toSet();
        final paths = <String>{};
        final createdFiles = <File>[];
        try {
          for (final item in files) {
            if (item is! Map<String, Object?>) {
              throw const UpstreamError('Invalid file entry.');
            }
            if (selected != null && !selected.contains(item['path'])) {
              continue;
            }
            final relative = ArchiveExtractor.validateEntryPath(
              item['path']! as String,
            );
            final file = File(resolvePathWithinRoot(destination, relative));
            if (!paths.add(file.path)) {
              throw const ValidationError('Duplicate destination.');
            }
            await destination.create(recursive: true);
            var parent = file.parent;
            while (!path.equals(
              parent.absolute.path,
              destination.absolute.path,
            )) {
              if (parent.parent.path == parent.path ||
                  await FileSystemEntity.isLink(parent.path)) {
                throw const ForbiddenError('Unsafe download path.');
              }
              parent = parent.parent;
            }
            if (await FileSystemEntity.isLink(destination.path)) {
              throw const ForbiddenError('Unsafe download root.');
            }
            final url = item['url']! as String;
            await transport.download(url, file);
            createdFiles.add(file);
          }
        } catch (_) {
          for (final created in createdFiles) {
            try {
              if (await created.exists()) await created.delete();
            } on FileSystemException {
              // Best-effort cleanup of earlier files on mid-loop failure.
            }
          }
          rethrow;
        }
        return {'paths': paths.toList(growable: false)};
      }
      return result;
    } finally {
      if (httpClient == null) transport.client.close();
    }
  }
}

/// One interactive login. The host fills secret fields after the JS call.
/// A challenge retains only transient cookies and the provider's form state.
final class ProviderLogin {
  ProviderLogin(this.providerId, this.client);
  final String providerId;
  final http.Client client;
  final _cookies = <ProviderCookie>[];
  Map<String, Object?>? _challenge;

  /// Returns a verified cookie export, or null if a second factor is required.
  Future<String?> submit(Map<String, String> credentials) async {
    final extension = await ProviderExtension.load(providerId);
    final manifest = await extension.describe();
    if (manifest['accountUnavailable'] case final String reason) {
      throw ServiceUnavailableError(reason);
    }
    final domain = manifest['cookieDomain']! as String;
    if (extension.isPython && manifest['localSession'] == true) {
      if (manifest['transport'] != 'library' ||
          !(manifest['capabilities']! as List).contains('login') ||
          credentials.length != 2 ||
          (credentials['username'] ?? '').trim().isEmpty ||
          (credentials['password'] ?? '').trim().isEmpty) {
        throw const ValidationError('Invalid provider sign-in.');
      }
      final hosts = (manifest['hosts']! as List).cast<String>().toSet();
      final policy = _Transport(client, hosts, domain, []);
      List<Object?>? session;
      final verified = await PythonHost.invoke(
        await ProviderExtension.directory(),
        providerId,
        {'operation': 'login', 'input': <String, Object?>{}},
        policy.libraryPermit,
        privateInput: credentials,
        receiveSession: (value) => session = value,
      );
      if (verified['verified'] != true || session == null || session!.isEmpty) {
        throw const ValidationError('Provider session was not verified.');
      }
      final extra = manifest['downloadDomain'] as String?;
      final hasGrant =
          extra != null &&
          session!.whereType<AdapterMessage>().any((c) => c['domain'] == extra);
      return jsonEncode(
        parseScopedSession(
          session!,
          domain,
          downloadDomain: hasGrant ? extra : null,
        ),
      );
    }
    final transport = _Transport(client, {domain}, domain, _cookies);
    final origin = transport
        .validate(manifest['loginOrigin']! as String)
        .origin;
    final challenge = _challenge;
    _challenge = null;
    var submitted = false;
    final result = await extension.invoke(
      'login',
      {'challenge': ?challenge},
      request: (plan) async {
        if (plan['form'] case final Map<String, Object?> fields) {
          if (submitted ||
              transport.validate(plan['url']! as String).origin != origin) {
            throw const ForbiddenError('Invalid login destination.');
          }
          submitted = true;
          final names = plan['secrets']! as Map<String, Object?>;
          final form = <String, String>{...fields.cast<String, String>()};
          for (final entry in credentials.entries) {
            form[names[entry.key]! as String] = entry.value;
          }
          return transport.request({
            'url': plan['url'],
            'referer': plan['referer'],
          }, form: form);
        }
        return transport.request(plan);
      },
    );
    if (submitted &&
        challenge == null &&
        result['challenge'] is Map<String, Object?>) {
      _challenge = result['challenge']! as Map<String, Object?>;
      return null;
    }
    if (!submitted || result['verified'] != true || _cookies.isEmpty) {
      throw const ValidationError('Provider sign-in failed.');
    }
    _cookies.removeWhere(
      (cookie) =>
          cookie.domain == Uri.parse(origin).host && cookie.domain != domain,
    );
    if (_cookies.isEmpty) throw const ValidationError('No provider session.');
    return jsonEncode(_cookies.map((c) => c.toJson()).toList());
  }
}

class _Transport {
  _Transport(this.client, this.hosts, this.domain, this.cookies);
  final http.Client client;
  final Set<String> hosts;
  final String domain;
  final List<ProviderCookie> cookies;
  final Map<String, String> signed = {};
  int remaining = 8 * 1024 * 1024 * 1024;

  Uri validate(String raw) {
    final uri = validatePublicHttpUrl(
      raw,
      httpsOnly: true,
      allowedHosts: hosts,
    );
    if (uri == null || uri.port != 443 || uri.userInfo.isNotEmpty) {
      throw const ForbiddenError('Provider URL denied.');
    }
    return uri;
  }

  String _cookieHeader(Uri url) {
    return signed[url.origin] ??
        (url.host == domain || url.host.endsWith('.$domain')
            ? cookies
                  .where(
                    (c) =>
                        !c.isExpired() &&
                        (url.host == c.domain ||
                            url.host.endsWith('.${c.domain}')) &&
                        (url.path == c.path ||
                            url.path.startsWith(
                              c.path.endsWith('/') ? c.path : '${c.path}/',
                            )),
                  )
                  .map((c) => '${c.name}=${c.value}')
                  .join('; ')
            : '');
  }

  void _rotate(Uri url, String? rotated) {
    if (rotated != null &&
        (url.host == domain || url.host.endsWith('.$domain'))) {
      for (final field in rotated.split(RegExp(r',(?=\s*[^;,=\s]+=)'))) {
        try {
          if (field.isEmpty) continue;
          final updated = Cookie.fromSetCookieValue(field.trim());
          final scope = normalizeProviderCookieDomain(
            updated.domain ?? url.host,
          );
          if (scope == null ||
              !(scope == domain || scope.endsWith('.$domain')) ||
              !(url.host == scope || url.host.endsWith('.$scope'))) {
            continue;
          }
          final path = updated.path ?? '/';
          cookies.removeWhere(
            (c) =>
                c.name == updated.name && c.domain == scope && c.path == path,
          );
          if ((updated.maxAge ?? 1) <= 0 || cookies.length >= 100) continue;
          cookies.addAll(
            filterValidProviderCookies([
              ProviderCookie(
                name: updated.name,
                value: updated.value,
                domain: scope,
                path: path,
                expiresAt: updated.expires,
              ),
            ]),
          );
        } on FormatException {
          continue;
        } on HttpException {
          continue;
        }
      }
    }
  }

  String _scope(Map<String, Object?> plan, String text, String? setCookie) {
    if (plan['captureCookies'] case final String key) {
      final Map<String, Object?> data;
      try {
        final decoded = jsonDecode(text);
        if (decoded is! Map<String, Object?> ||
            decoded[plan['scopeField']] is! String) {
          throw const FormatException();
        }
        data = decoded;
      } on FormatException {
        throw const UpstreamError('Invalid provider authorization response.');
      }
      final credentials = data.remove(key);
      final scope = validate(data[plan['scopeField']]! as String);
      final pairs = <String>[];
      for (final field in (setCookie ?? '').split(
        RegExp(r',(?=\s*[^;,=\s]+=)'),
      )) {
        try {
          if (field.isEmpty) continue;
          final updated = Cookie.fromSetCookieValue(field.trim());
          final host = normalizeProviderCookieDomain(updated.domain ?? '');
          if (host != null &&
              (scope.host == host || scope.host.endsWith('.$host')) &&
              updated.value.isNotEmpty) {
            pairs.add('${updated.name}=${updated.value}');
          }
        } on FormatException {
          continue;
        } on HttpException {
          continue;
        }
      }
      if (credentials is Map<String, Object?>) {
        for (final entry in credentials.entries) {
          if (!RegExp(r'^[\w-]+$').hasMatch(entry.key) ||
              entry.value is! String ||
              !RegExp(r'^[\x21-\x3a\x3c-\x7e]+$')
                  .hasMatch(entry.value! as String)) {
            throw const ForbiddenError('Invalid scoped cookie.');
          }
          pairs.add('${entry.key}=${entry.value}');
        }
      }
      signed[scope.origin] = pairs.join('; ');
      text = jsonEncode({plan['scopeField']! as String: scope.toString()});
    }
    return text;
  }

  /// Library clients perform their own I/O. Only authorize a single public
  /// endpoint here, with no headers, credentials or response replay.
  Future<AdapterMessage> libraryPermit(AdapterMessage plan) async {
    final network = client;
    final url = validate(plan['url']! as String);
    if (network is! PublicHttpClient ||
        plan.length != 1 ||
        !hosts.contains(url.host) ||
        cookies.isNotEmpty) {
      throw const ForbiddenError('Library connection denied.');
    }
    final address = await network.resolvePublicAddress(url);
    await HostPacer.shared.wait(url);
    return {
      'host': url.host,
      'url': url.toString(),
      'address': address.address,
    };
  }

  Future<http.StreamedResponse> send(
    String raw, {
    String? body,
    String? referer,
    Map<String, String>? form,
  }) async {
    var url = validate(raw);
    for (var i = 0; i < 6; i++) {
      final request = http.Request(
        body == null && form == null ? 'GET' : 'POST',
        url,
      )..followRedirects = false;
      if (form != null) {
        request.bodyFields = form;
        request.headers['origin'] = url.origin;
      } else if (body != null) {
        request.headers['content-type'] = 'application/json';
        request.body = body;
      }
      if (referer != null) {
        request.headers['referer'] = validate(referer).toString();
      }
      final header = _cookieHeader(url);
      if (header.isNotEmpty) request.headers['cookie'] = header;
      await HostPacer.shared.wait(request.url);
      final response = await client.send(request);
      _rotate(url, response.headers['set-cookie']);
      if (response.statusCode == 403 &&
          response.headers['cf-mitigated'] == 'challenge') {
        await response.stream.listen(null).cancel();
        throw const ForbiddenError(
          'Provider requires browser verification.',
          code: 'provider_browser_required',
        );
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        await response.stream.listen(null).cancel();
        throw const UnauthorizedError('Provider session rejected.');
      }
      final location = response.headers['location'];
      if (!response.isRedirect || location == null) return response;
      await response.stream.listen(null).cancel();
      final next = validate(url.resolve(location).toString());
      if (form != null) {
        if (![301, 302, 303].contains(response.statusCode)) {
          throw const ForbiddenError('Login redirect denied.');
        }
        form = null;
        referer = null;
      }
      if (body != null) {
        if ([301, 302, 303].contains(response.statusCode)) {
          body = null;
        } else if (next.origin != url.origin) {
          throw const ForbiddenError('Cross-origin POST denied.');
        }
      }
      url = next;
    }
    throw const UpstreamError('Too many provider redirects.');
  }

  Future<Map<String, Object?>> request(
    Map<String, Object?> plan, {
    Map<String, String>? form,
  }) async {
    final response = await send(
      plan['url']! as String,
      form: form,
      body: plan['body'] as String?,
      referer: plan['referer'] as String?,
    );
    if (plan['probe'] == true &&
        (response.headers.containsKey('content-disposition') ||
            response.headers['content-type']?.contains('application/') ==
                true)) {
      await response.stream.listen(null).cancel();
      return {'archive': true, 'status': response.statusCode};
    }
    final bytes = <int>[];
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > 16 * 1024 * 1024) {
        throw const UpstreamError('Provider response too large.');
      }
      bytes.addAll(chunk);
    }
    var text = utf8.decode(bytes, allowMalformed: true);
    text = _scope(plan, text, response.headers['set-cookie']);
    for (final cookie in cookies) {
      if (cookie.value.length >= 4 && text.contains(cookie.value)) {
        throw const UpstreamError('Provider echoed session data.');
      }
    }
    for (final header in signed.values) {
      for (final segment in header.split(';')) {
        final separator = segment.indexOf('=');
        if (separator > 0) {
          final value = segment.substring(separator + 1).trim();
          if (value.length >= 4 && text.contains(value)) {
            throw const UpstreamError('Provider echoed session data.');
          }
        }
      }
    }
    return {
      'status': response.statusCode,
      'body': text,
      if (form != null) 'url': response.request?.url.toString(),
    };
  }

  Future<void> download(String raw, File file) async {
    final response = await send(raw);
    if (response.statusCode != 200) {
      await response.stream.listen(null).cancel();
      throw const UpstreamError('Provider download failed.');
    }
    await file.parent.create(recursive: true);
    await file.create(exclusive: true);
    final sink = file.openWrite();
    try {
      await sink.addStream(
        response.stream.map((chunk) {
          remaining -= chunk.length;
          if (remaining < 0) {
            throw const UpstreamError('Download limit exceeded.');
          }
          return chunk;
        }),
      );
      await sink.close();
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {
        // Best-effort close before removing partial download.
      }
      try {
        if (await file.exists()) await file.delete();
      } on FileSystemException {
        // Best-effort cleanup of partial download.
      }
      rethrow;
    }
  }
}
