import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr/src/storage/issue_repository.dart';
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
    database.settings.set('allowAdultContent', 'true');
    database.settings.set('sfwWebhookUrl', 'https://hooks.example.com/sfw');
    database.settings.set('adultWebhookUrl', 'https://hooks.example.com/adult');

    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      notificationHttpClient: notificationClient,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    database.users.createUser(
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
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      now: fixedNow,
    );
    database.users.createUser(
      username: 'alice',
      displayName: 'Alice',
      passwordHash: passwordHash,
      now: fixedNow,
    );
    database.users.createUser(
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
    database.settings.set('allowAdultContent', 'true');
    database.settings.set('sfwWebhookUrl', 'https://hooks.example.com/sfw');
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
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    database.users.createUser(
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
    database.settings.set('adultWebhookUrl', 'https://hooks.example.com/adult');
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

    database.library.upsertLibraryItem(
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

  test('GET /api/v1/issues paginates with SQL adult filtering, retry-after-ratchet, and bounds validation', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 10, 0);
    final database = UniseerrDatabase.inMemory()
      ..settings.set('allowAdultContent', 'true');
    final hasher = FakePasswordHasher();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    final sfwUser = database.users.createUser(
      username: 'sfw',
      displayName: 'SFW',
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
      username: 'sfw',
      password: 'Password123!',
    );

    for (var index = 1; index <= 3; index += 1) {
      database.issues.createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'sfw-$index',
        ),
        title: 'SFW Issue $index',
        isAdult: false,
        issueType: IssueType.audio,
        createdByUserId: sfwUser.id,
        message: 'Issue $index',
        now: fixedNow.add(Duration(minutes: index)),
      );
    }
    for (var index = 1; index <= 2; index += 1) {
      database.issues.createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'anilist',
          externalId: 'adult-$index',
        ),
        title: 'Adult Issue $index',
        isAdult: true,
        issueType: IssueType.video,
        createdByUserId: sfwUser.id,
        message: 'Adult $index',
        now: fixedNow.add(Duration(minutes: 10 + index)),
      );
    }
    final ratchetedMedia = CanonicalMediaId(
      mediaType: MediaType.anime,
      providerId: 'anilist',
      externalId: 'ratchet-issue',
    );
    final ratchetedCreated = database.issues.createIssueWithComment(
      mediaId: ratchetedMedia,
      title: 'Ratcheted Issue',
      isAdult: false,
      issueType: IssueType.other,
      createdByUserId: sfwUser.id,
      message: 'Will ratchet',
      now: fixedNow.add(const Duration(minutes: 20)),
    );
    database.library.upsertLibraryItem(
      id: ratchetedMedia,
      title: 'Ratcheted Issue',
      isAdult: true,
    );

    for (final query in const <String>[
      'limit=0',
      'limit=201',
      'limit=-1',
      'offset=-1',
      'limit=abc',
    ]) {
      final badResp = await _sendJson(
        app,
        'GET',
        '/api/v1/issues?$query',
        cookie: adminCookie,
      );
      expect(badResp.statusCode, 400, reason: 'Expected 400 for ?$query');
    }

    final sfwPage1Resp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?limit=2&offset=0',
      cookie: sfwCookie,
    );
    expect(sfwPage1Resp.statusCode, 200);
    final sfwPage1 =
        jsonDecode(await sfwPage1Resp.readAsString()) as Map<String, Object?>;
    expect(sfwPage1['total'], 3);
    expect(sfwPage1['limit'], 2);
    expect(sfwPage1['offset'], 0);
    expect(sfwPage1['hasMore'], isTrue);
    expect(
      (sfwPage1['items'] as List).cast<Map<String, Object?>>().map(
        (item) => item['externalId'],
      ),
      <String>['sfw-3', 'sfw-2'],
    );
    expect(
      database.issues.getIssueById(ratchetedCreated.issue.id)!.isAdult,
      isTrue,
    );

    final sfwPage2Resp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?limit=2&offset=2',
      cookie: sfwCookie,
    );
    final sfwPage2 =
        jsonDecode(await sfwPage2Resp.readAsString()) as Map<String, Object?>;
    expect(sfwPage2['total'], 3);
    expect(sfwPage2['hasMore'], isFalse);
    expect(
      (sfwPage2['items'] as List).cast<Map<String, Object?>>().map(
        (item) => item['externalId'],
      ),
      <String>['sfw-1'],
    );

    final adminDefaultResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues',
      cookie: adminCookie,
    );
    final adminDefault = jsonDecode(
      await adminDefaultResp.readAsString(),
    ) as Map<String, Object?>;
    expect(adminDefault['total'], 6);
    expect(adminDefault['limit'], 100);
    expect(adminDefault['offset'], 0);
    expect(adminDefault['hasMore'], isFalse);
  });

  test('GET /api/v1/issues supports SQL q search across pages, escapes LIKE wildcards, and enforces AdultPolicy', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 10, 0);
    final database = UniseerrDatabase.inMemory()
      ..settings.set('allowAdultContent', 'true');
    final hasher = FakePasswordHasher();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    final sfwUser = database.users.createUser(
      username: 'sfw',
      displayName: 'SFW',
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
      username: 'sfw',
      password: 'Password123!',
    );

    // Seed oldest item on page 2 (with limit=1) containing wildcard chars and unique comment text.
    database.issues
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'needle-iss-42',
        ),
        title: '100%_Literal Issue',
        isAdult: false,
        issueType: IssueType.audio,
        createdByUserId: sfwUser.id,
        message: 'Out of sync dialogue track',
        now: fixedNow,
      )
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'anilist',
          externalId: 'decoy-2',
        ),
        title: '1000X Decoy Issue',
        isAdult: false,
        issueType: IssueType.video,
        createdByUserId: sfwUser.id,
        message: 'Minor banding artifact',
        now: fixedNow.add(const Duration(minutes: 1)),
      )
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.manga,
          providerId: 'tmdb',
          externalId: 'adult-secret',
        ),
        title: 'Secret Needle Adult 100%_Literal',
        isAdult: true,
        issueType: IssueType.other,
        createdByUserId: sfwUser.id,
        message: 'Out of sync adult track',
        now: fixedNow.add(const Duration(minutes: 2)),
      );

    // Title wildcard escape across pages while hiding adult rows from SFW users.
    final titleResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?q=${Uri.encodeQueryComponent('100%_literal')}&limit=1&offset=0',
      cookie: sfwCookie,
    );
    expect(titleResp.statusCode, 200);
    final titlePage =
        jsonDecode(await titleResp.readAsString()) as Map<String, Object?>;
    expect(titlePage['total'], 1);
    expect(titlePage['hasMore'], isFalse);
    expect(
      ((titlePage['items'] as List).single
          as Map<String, Object?>)['externalId'],
      'needle-iss-42',
    );

    final adminWildcardResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?q=${Uri.encodeQueryComponent('100%_literal')}',
      cookie: adminCookie,
    );
    final adminWildcard = jsonDecode(
      await adminWildcardResp.readAsString(),
    ) as Map<String, Object?>;
    expect(adminWildcard['total'], 2);

    // Raw '%' must not match decoy rows.
    final percentResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?q=${Uri.encodeQueryComponent('%')}',
      cookie: sfwCookie,
    );
    final percentPage =
        jsonDecode(await percentResp.readAsString()) as Map<String, Object?>;
    expect(percentPage['total'], 1);
    expect(
      ((percentPage['items'] as List).single
          as Map<String, Object?>)['externalId'],
      'needle-iss-42',
    );

    // Comment message (issue description) search across pages respects AdultPolicy.
    final commentResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?q=${Uri.encodeQueryComponent('out of sync')}&limit=1',
      cookie: sfwCookie,
    );
    final commentPage =
        jsonDecode(await commentResp.readAsString()) as Map<String, Object?>;
    expect(commentPage['total'], 1);
    expect(
      ((commentPage['items'] as List).single
          as Map<String, Object?>)['externalId'],
      'needle-iss-42',
    );

    // Provider ID and external ID searches.
    final providerResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?q=ANILIST&limit=1',
      cookie: sfwCookie,
    );
    final providerPage =
        jsonDecode(await providerResp.readAsString()) as Map<String, Object?>;
    expect(providerPage['total'], 1);
    expect(
      ((providerPage['items'] as List).single
          as Map<String, Object?>)['externalId'],
      'decoy-2',
    );

    final extIdResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?q=NEEDLE&limit=1',
      cookie: sfwCookie,
    );
    final extIdPage =
        jsonDecode(await extIdResp.readAsString()) as Map<String, Object?>;
    expect(extIdPage['total'], 1);
    expect(
      ((extIdPage['items'] as List).single
          as Map<String, Object?>)['externalId'],
      'needle-iss-42',
    );
  });

  test('GET /api/v1/issues escapes backslash/percent/underscore literals and isolates q search across users', () async {
    final fixedNow = DateTime.utc(2026, 12, 29, 10, 0);
    final database = UniseerrDatabase.inMemory()
      ..settings.set('allowAdultContent', 'true');
    final hasher = FakePasswordHasher();
    final app = UniseerrApp.create(
      config: UniseerrConfig(configDir: tempDir.path, allowAdultContent: true),
      database: database,
      passwordHasher: hasher,
      clock: () => fixedNow,
    );
    addTearDown(app.close);

    final passwordHash = await hasher.hash('Password123!');
    database.users.createInitialAdmin(
      username: 'admin',
      displayName: 'Admin',
      passwordHash: passwordHash,
      allowAdult: true,
      now: fixedNow,
    );
    final alice = database.users.createUser(
      username: 'alice',
      displayName: 'Alice',
      passwordHash: passwordHash,
      allowAdult: false,
      now: fixedNow,
    );
    final bob = database.users.createUser(
      username: 'bob',
      displayName: 'Bob',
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

    database.issues
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'iss-backslash',
        ),
        title: r'Path\Literal Issue',
        isAdult: false,
        issueType: IssueType.audio,
        createdByUserId: alice.id,
        message: 'Check backslash',
        now: fixedNow,
      )
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'iss-percent',
        ),
        title: 'Rate 100% Issue',
        isAdult: false,
        issueType: IssueType.video,
        createdByUserId: alice.id,
        message: 'Check percent',
        now: fixedNow.add(const Duration(minutes: 1)),
      )
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'iss-underscore',
        ),
        title: 'Word_Join Issue',
        isAdult: false,
        issueType: IssueType.subtitles,
        createdByUserId: alice.id,
        message: 'Check underscore',
        now: fixedNow.add(const Duration(minutes: 2)),
      )
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'iss-decoy',
        ),
        title: 'PathLiteral Rate 100X WordXJoin Issue',
        isAdult: false,
        issueType: IssueType.other,
        createdByUserId: alice.id,
        message: 'Plain decoy message',
        now: fixedNow.add(const Duration(minutes: 3)),
      )
      ..createIssueWithComment(
        mediaId: CanonicalMediaId(
          mediaType: MediaType.movie,
          providerId: 'tmdb',
          externalId: 'bob-private-iss',
        ),
        title: 'Bob Private Issue Title',
        isAdult: false,
        issueType: IssueType.audio,
        createdByUserId: bob.id,
        message: 'Bob secret comment phrase',
        now: fixedNow.add(const Duration(minutes: 4)),
      );

    for (final (needle, expectedExtId) in const <(String, String)>[
      (r'\', 'iss-backslash'),
      ('%', 'iss-percent'),
      ('_', 'iss-underscore'),
    ]) {
      final resp = await _sendJson(
        app,
        'GET',
        '/api/v1/issues?q=${Uri.encodeQueryComponent(needle)}',
        cookie: aliceCookie,
      );
      expect(resp.statusCode, 200);
      final page =
          jsonDecode(await resp.readAsString()) as Map<String, Object?>;
      expect(
        page['total'],
        1,
        reason: 'Expected literal match only for "$needle"',
      );
      expect(
        ((page['items'] as List).single as Map<String, Object?>)['externalId'],
        expectedExtId,
      );
    }

    // Cross-user RBAC isolation: Alice cannot match Bob's issue title or comment.
    for (final term in const <String>[
      'Bob Private Issue Title',
      'Bob secret comment phrase',
    ]) {
      final aliceResp = await _sendJson(
        app,
        'GET',
        '/api/v1/issues?q=${Uri.encodeQueryComponent(term)}',
        cookie: aliceCookie,
      );
      expect(aliceResp.statusCode, 200);
      final alicePage =
          jsonDecode(await aliceResp.readAsString()) as Map<String, Object?>;
      expect(
        alicePage['total'],
        0,
        reason: 'Alice must not see Bob issue matching "$term"',
      );
      expect(alicePage['items'], isEmpty);
    }

    // Admin can search Bob's issue by comment message.
    final adminResp = await _sendJson(
      app,
      'GET',
      '/api/v1/issues?q=${Uri.encodeQueryComponent('Bob secret comment phrase')}',
      cookie: adminCookie,
    );
    expect(adminResp.statusCode, 200);
    final adminPage =
        jsonDecode(await adminResp.readAsString()) as Map<String, Object?>;
    expect(adminPage['total'], 1);
  });
}
