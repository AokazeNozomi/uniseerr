import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/uniseerr.dart';

import 'test_support.dart';

Future<shelf.Response> _sendJson(
  UniseerrApp app,
  String method,
  String path, {
  String? cookie,
  Object? body,
}) async {
  return await app.handler(
    shelf.Request(
      method,
      Uri.parse('http://localhost:8080$path'),
      headers: <String, String>{
        'cookie': ?cookie,
        if (body != null) 'content-type': 'application/json',
        if (method != 'GET' && method != 'HEAD')
          'origin': 'http://localhost:8080',
      },
      body: body != null ? jsonEncode(body) : null,
    ),
  );
}

Future<String> _login(
  UniseerrApp app, {
  required String username,
  required String password,
}) async {
  final response = await _sendJson(
    app,
    'POST',
    '/api/v1/auth/login',
    body: <String, Object?>{'username': username, 'password': password},
  );
  expect(response.statusCode, 200, reason: await response.readAsString());
  return 'uniseerr_session=${extractCookieValue(response.headers['set-cookie']!, 'uniseerr_session')}';
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = createPackageTestTempDir('uniseerr_issues_test_');
  });

  test('supports full issue lifecycle, comments, filtering, cascade delete, and SFW notifications', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 10, 0);
    final notifications = <({Uri uri, Map<String, Object?> payload})>[];
    final notificationClient = MockClient((request) async {
      notifications.add((
        uri: request.url,
        payload: Map<String, Object?>.from(jsonDecode(request.body) as Map),
      ));
      return http.Response('{}', 200);
    });

    final database = UniseerrDatabase.inMemory();
    final hasher = FakePasswordHasher();
    database.setSetting('allowAdultContent', 'true');
    database.setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw');
    database.setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');

    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      notificationHttpClient: notificationClient,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    database.createUser(
      username: 'alice',
      displayName: 'Alice',
      passwordHash: passwordHash,
      allowAdult: false,
      now: fixedNow,
    );

    final adminCookie = await _login(
      app,
      username: 'admin',
      password: 'Password123!',
    );
    final aliceCookie = await _login(
      app,
      username: 'alice',
      password: 'Password123!',
    );

    // Create SFW issue with initial comment
    final createRes = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: aliceCookie,
      body: <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'TMDB',
        'externalId': '94605',
        'title': 'Arcane',
        'isAdult': false,
        'issueType': 'subtitles',
        'problemSeason': 1,
        'problemEpisode': 3,
        'message': 'English subtitles are out of sync by 2 seconds.',
      },
    );
    final createBody = await createRes.readAsString();
    expect(createRes.statusCode, 201, reason: createBody);
    final created = jsonDecode(createBody) as Map<String, Object?>;
    final issueId = created['id'] as String;
    expect(created['providerId'], 'tmdb');
    expect(created['status'], 'open');
    expect(created['issueType'], 'subtitles');
    expect(created['problemSeason'], 1);
    expect(created['problemEpisode'], 3);
    expect(created['commentCount'], 1);
    expect((created['comments'] as List).length, 1);

    // Notification routed to SFW webhook
    expect(notifications, hasLength(1));
    expect(notifications.single.uri.path, '/sfw');
    expect(notifications.single.payload['event'], 'issue_created');
    expect(notifications.single.payload['isAdult'], isFalse);

    // Validation errors
    final badAdultRes = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: aliceCookie,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '100',
        'title': 'Missing Adult Bool',
        'issueType': 'video',
        'message': 'Broken video',
      },
    );
    expect(badAdultRes.statusCode, 400);

    final badSeasonRes = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: aliceCookie,
      body: <String, Object?>{
        'mediaType': 'tv',
        'providerId': 'tmdb',
        'externalId': '100',
        'title': 'Bad Season',
        'isAdult': false,
        'issueType': 'video',
        'problemSeason': 0,
        'message': 'Broken video',
      },
    );
    expect(badSeasonRes.statusCode, 400);

    final tooLongRes = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: aliceCookie,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '100',
        'title': 'Too Long',
        'isAdult': false,
        'issueType': 'other',
        'message': 'x' * 2001,
      },
    );
    expect(tooLongRes.statusCode, 400);

    // Add comment as admin
    final commentRes = await _sendJson(
      app,
      'POST',
      '/api/v1/issues/$issueId/comments',
      cookie: adminCookie,
      body: <String, Object?>{'message': 'Checking subtitle track timing.'},
    );
    expect(commentRes.statusCode, 201, reason: await commentRes.readAsString());
    expect(notifications, hasLength(2));
    expect(notifications.last.uri.path, '/sfw');
    expect(notifications.last.payload['event'], 'issue_comment');

    // Get issue detail includes both comments
    final detailRes = await _sendJson(
      app,
      'GET',
      '/api/v1/issues/$issueId',
      cookie: aliceCookie,
    );
    expect(detailRes.statusCode, 200);
    final detail =
        jsonDecode(await detailRes.readAsString()) as Map<String, Object?>;
    expect(detail['commentCount'], 2);
    final comments = detail['comments'] as List;
    expect(comments, hasLength(2));
    expect(
      (comments[0] as Map)['message'],
      'English subtitles are out of sync by 2 seconds.',
    );
    expect((comments[1] as Map)['message'], 'Checking subtitle track timing.');

    // List filters
    final filterOpenRes = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?status=open&issueType=subtitles',
      cookie: adminCookie,
    );
    expect(filterOpenRes.statusCode, 200);
    expect(
      ((jsonDecode(await filterOpenRes.readAsString()) as Map)['items'] as List)
          .length,
      1,
    );
    final filterAudioRes = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?issueType=audio',
      cookie: adminCookie,
    );
    expect(filterAudioRes.statusCode, 200);
    expect(
      ((jsonDecode(await filterAudioRes.readAsString()) as Map)['items']
              as List)
          .length,
      0,
    );

    // Resolve issue -> sends issue_resolved notification
    final resolveRes = await _sendJson(
      app,
      'POST',
      '/api/v1/issues/$issueId/status',
      cookie: adminCookie,
      body: <String, Object?>{'status': 'resolved'},
    );
    expect(resolveRes.statusCode, 200);
    final resolved =
        jsonDecode(await resolveRes.readAsString()) as Map<String, Object?>;
    expect(resolved['status'], 'resolved');
    expect(resolved['resolvedByUsername'], 'admin');
    expect(resolved['resolvedAt'], isNotNull);
    expect(notifications, hasLength(3));
    expect(notifications.last.payload['event'], 'issue_resolved');

    // Reopening clears resolved metadata and does not emit issue_resolved
    final reopenRes = await _sendJson(
      app,
      'POST',
      '/api/v1/issues/$issueId/status',
      cookie: adminCookie,
      body: <String, Object?>{'status': 'open'},
    );
    expect(reopenRes.statusCode, 200);
    final reopened =
        jsonDecode(await reopenRes.readAsString()) as Map<String, Object?>;
    expect(reopened['status'], 'open');
    expect(reopened.containsKey('resolvedAt'), isFalse);
    expect(reopened.containsKey('resolvedByUserId'), isFalse);
    expect(notifications, hasLength(3));

    // Delete issue cascades comments
    final deleteRes = await _sendJson(
      app,
      'DELETE',
      '/api/v1/issues/$issueId',
      cookie: adminCookie,
    );
    expect(deleteRes.statusCode, 204);

    final remainingComments = database.manager.database.select(
      'SELECT COUNT(*) AS count FROM media_issue_comments WHERE issue_id = ?;',
      <Object?>[int.parse(issueId)],
    );
    expect(remainingComments.first['count'], 0);

    final missingRes = await _sendJson(
      app,
      'GET',
      '/api/v1/issues/$issueId',
      cookie: adminCookie,
    );
    expect(missingRes.statusCode, 404);
  });

  test('enforces RBAC ownership and admin-only mutations', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 10, 0);
    final database = UniseerrDatabase.inMemory();
    final hasher = FakePasswordHasher();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path),
      database: database,
      passwordHasher: hasher,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      now: fixedNow,
    );
    database.createUser(
      username: 'alice',
      displayName: 'Alice',
      passwordHash: passwordHash,
      now: fixedNow,
    );
    database.createUser(
      username: 'bob',
      displayName: 'Bob',
      passwordHash: passwordHash,
      now: fixedNow,
    );

    final adminCookie = await _login(
      app,
      username: 'admin',
      password: 'Password123!',
    );
    final aliceCookie = await _login(
      app,
      username: 'alice',
      password: 'Password123!',
    );
    final bobCookie = await _login(
      app,
      username: 'bob',
      password: 'Password123!',
    );

    // Unauthenticated rejected
    expect((await _sendJson(app, 'GET', '/api/v1/issues')).statusCode, 401);

    // Alice creates an issue
    final aliceCreate = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: aliceCookie,
      body: <String, Object?>{
        'mediaType': 'movie',
        'providerId': 'tmdb',
        'externalId': '42',
        'title': 'Alice Movie',
        'isAdult': false,
        'issueType': 'audio',
        'message': 'No surround channel.',
      },
    );
    expect(aliceCreate.statusCode, 201);
    final aliceIssueId =
        (jsonDecode(await aliceCreate.readAsString()) as Map)['id'] as String;

    // Bob sees empty list; admin sees Alice's issue
    final bobList = await _sendJson(
      app,
      'GET',
      '/api/v1/issues',
      cookie: bobCookie,
    );
    expect(bobList.statusCode, 200);
    expect((jsonDecode(await bobList.readAsString()) as Map)['items'], isEmpty);

    final adminList = await _sendJson(
      app,
      'GET',
      '/api/v1/issues',
      cookie: adminCookie,
    );
    expect(
      ((jsonDecode(await adminList.readAsString()) as Map)['items'] as List)
          .length,
      1,
    );

    // Bob cannot view or comment on Alice's issue
    expect(
      (await _sendJson(
        app,
        'GET',
        '/api/v1/issues/$aliceIssueId',
        cookie: bobCookie,
      )).statusCode,
      403,
    );
    expect(
      (await _sendJson(
        app,
        'POST',
        '/api/v1/issues/$aliceIssueId/comments',
        cookie: bobCookie,
        body: <String, Object?>{'message': 'Snooping comment'},
      )).statusCode,
      403,
    );

    // Alice (owner) cannot resolve or delete her own issue
    expect(
      (await _sendJson(
        app,
        'POST',
        '/api/v1/issues/$aliceIssueId/status',
        cookie: aliceCookie,
        body: <String, Object?>{'status': 'resolved'},
      )).statusCode,
      403,
    );
    expect(
      (await _sendJson(
        app,
        'DELETE',
        '/api/v1/issues/$aliceIssueId',
        cookie: aliceCookie,
      )).statusCode,
      403,
    );
  });

  test('enforces AdultPolicy hiding, monotonic ratcheting, and strict adult webhook isolation', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 10, 0);
    final notifications = <({Uri uri, Map<String, Object?> payload})>[];
    final notificationClient = MockClient((request) async {
      notifications.add((
        uri: request.url,
        payload: Map<String, Object?>.from(jsonDecode(request.body) as Map),
      ));
      return http.Response('{}', 200);
    });

    final database = UniseerrDatabase.inMemory();
    final hasher = FakePasswordHasher();
    database.setSetting('allowAdultContent', 'true');
    database.setSetting('sfwWebhookUrl', 'https://hooks.example.com/sfw');
    // Intentionally omit adultWebhookUrl first to verify NO fallback to SFW.

    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      notificationHttpClient: notificationClient,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    database.createUser(
      username: 'sfw_user',
      displayName: 'SFW User',
      passwordHash: passwordHash,
      allowAdult: false,
      now: fixedNow,
    );

    final adminCookie = await _login(
      app,
      username: 'admin',
      password: 'Password123!',
    );
    final sfwCookie = await _login(
      app,
      username: 'sfw_user',
      password: 'Password123!',
    );

    // SFW user cannot create an adult issue
    final deniedAdultCreate = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: sfwCookie,
      body: <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'anilist',
        'externalId': '999',
        'title': 'Adult Manga',
        'isAdult': true,
        'issueType': 'other',
        'message': 'Missing chapter',
      },
    );
    expect(deniedAdultCreate.statusCode, 403);
    expect(
      ((jsonDecode(await deniedAdultCreate.readAsString()) as Map)['error']
          as Map)['code'],
      'adult_policy_denied',
    );

    // Adult issue created with NO adultWebhookUrl must NOT fall back to sfwWebhookUrl
    final adultCreate = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: adminCookie,
      body: <String, Object?>{
        'mediaType': 'manga',
        'providerId': 'anilist',
        'externalId': '999',
        'title': 'Adult Manga',
        'isAdult': true,
        'issueType': 'video',
        'message': 'Corrupt page scan',
      },
    );
    expect(adultCreate.statusCode, 201);
    final adultIssueId =
        (jsonDecode(await adultCreate.readAsString()) as Map)['id'] as String;
    expect(notifications, isEmpty);

    // Configure adultWebhookUrl and verify comment + resolve go ONLY to /adult
    database.setSetting('adultWebhookUrl', 'https://hooks.example.com/adult');
    final adultComment = await _sendJson(
      app,
      'POST',
      '/api/v1/issues/$adultIssueId/comments',
      cookie: adminCookie,
      body: <String, Object?>{'message': 'Investigating.'},
    );
    expect(adultComment.statusCode, 201);
    expect(notifications, hasLength(1));
    expect(notifications.single.uri.path, '/adult');
    expect(notifications.single.payload['isAdult'], isTrue);

    final adultResolve = await _sendJson(
      app,
      'POST',
      '/api/v1/issues/$adultIssueId/status',
      cookie: adminCookie,
      body: <String, Object?>{'status': 'resolved'},
    );
    expect(adultResolve.statusCode, 200);
    expect(notifications, hasLength(2));
    expect(notifications.last.uri.path, '/adult');
    expect(notifications.last.payload['event'], 'issue_resolved');
    expect(notifications.last.payload['isAdult'], isTrue);

    // Ratcheting: SFW user creates an issue for a title that later becomes adult in library_items
    final sfwCreated = await _sendJson(
      app,
      'POST',
      '/api/v1/issues',
      cookie: sfwCookie,
      body: <String, Object?>{
        'mediaType': 'anime',
        'providerId': 'anilist',
        'externalId': '777',
        'title': 'Later Ratcheted Anime',
        'isAdult': false,
        'issueType': 'audio',
        'message': 'Audio drift',
      },
    );
    expect(sfwCreated.statusCode, 201);
    final ratchetedId =
        (jsonDecode(await sfwCreated.readAsString()) as Map)['id'] as String;

    database.upsertLibraryItem(
      id: CanonicalMediaId(
        mediaType: MediaType.anime,
        providerId: 'anilist',
        externalId: '777',
      ),
      title: 'Later Ratcheted Anime',
      isAdult: true,
    );

    // SFW user's list hides the ratcheted issue and ratchets media_issues.is_adult to 1
    final sfwList = await _sendJson(
      app,
      'GET',
      '/api/v1/issues',
      cookie: sfwCookie,
    );
    expect(sfwList.statusCode, 200);
    expect((jsonDecode(await sfwList.readAsString()) as Map)['items'], isEmpty);

    final storedRow = database.manager.database.select(
      'SELECT is_adult FROM media_issues WHERE id = ?;',
      <Object?>[int.parse(ratchetedId)],
    );
    expect(storedRow.first['is_adult'], 1);

    // Direct GET returns 403 adult_policy_denied even for owner
    final deniedGet = await _sendJson(
      app,
      'GET',
      '/api/v1/issues/$ratchetedId',
      cookie: sfwCookie,
    );
    expect(deniedGet.statusCode, 403);
    expect(
      ((jsonDecode(await deniedGet.readAsString()) as Map)['error']
          as Map)['code'],
      'adult_policy_denied',
    );
  });
}
