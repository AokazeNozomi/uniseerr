import 'dart:io';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_core/arr_runner.dart';
import 'package:uniseerr_core/uniseerr_core.dart';
import 'package:unisource_api/unisource_api.dart';

import 'artifact_stage_store.dart';
import 'inkarr_unisource_host.dart';

/// Authenticated HTTP server exposing Inkarr Runner RPC v1 over
/// [ArrRunnerRpcServer].
final class RunnerRpcServer {
  RunnerRpcServer({
    required String runnerToken,
    required this.stageStore,
    required this.unisourceHost,
    required this.mediaFetcher,
    SecretRedactor? redactor,
    this._logger,
  }) : _redactor = redactor ?? unisourceHost.redactor {
    _server = ArrRunnerRpcServer(
      runnerToken: runnerToken,
      mediaFetcher: mediaFetcher,
      onStageArtifact: _handleStageArtifact,
      onDeleteArtifact: _handleDeleteArtifact,
      healthPayload: () => <String, Object?>{
        'status': 'ok',
        'ecosystems': unisourceHost.ecosystems,
        'allowJvmExtensions': unisourceHost.allowJvmExtensions,
      },
      registerRoutes: (Router router) {
        router
          ..post('/rpc/v1/catalogs/fetch', _handleFetchCatalog)
          ..post('/rpc/v1/sessions/browse', _handleBrowse)
          ..post('/rpc/v1/sessions/search', _handleSearch)
          ..post('/rpc/v1/sessions/item', _handleItem)
          ..post('/rpc/v1/sessions/pages', _handlePages);
      },
      maxStageRequestBodyBytes: maxStageRequestBodyBytes,
      maxDefaultRequestBodyBytes: maxDefaultRequestBodyBytes,
      redactor: _redactor,
      logger: _logger,
    );
  }

  static const String tokenHeaderName = ArrRunnerRpcServer.tokenHeaderName;
  static const int maxStageRequestBodyBytes =
      ArrRunnerRpcServer.defaultMaxStageRequestBodyBytes;
  static const int maxDefaultRequestBodyBytes =
      ArrRunnerRpcServer.defaultMaxDefaultRequestBodyBytes;

  final ArtifactStageStore stageStore;
  final InkarrUnisourceHost unisourceHost;
  final RunnerMediaFetcher mediaFetcher;
  final SecretRedactor _redactor;
  final Logger? _logger;
  late final ArrRunnerRpcServer _server;

  /// Shelf handler for in-process testing or custom server mounting.
  shelf.Handler get handler => _server.handler;

  /// Binds and starts the HTTP server on [bindHost]:[port] with compression
  /// disabled via [ArrRunnerRpcServer].
  Future<HttpServer> start({required String bindHost, required int port}) =>
      _server.start(bindHost: bindHost, port: port);

  /// Stops accepting requests and closes the underlying HTTP server.
  Future<void> close({bool force = false}) => _server.close(force: force);

  Future<StageArtifactResponse> _handleStageArtifact(
    StageArtifactRequest stageRequest,
  ) async {
    final response = await stageStore.stage(stageRequest);
    unisourceHost.recordStagedApproval(
      response.stagedId,
      stageRequest,
      response.sha256,
    );
    return response;
  }

  Future<void> _handleDeleteArtifact(String stagedId) async {
    try {
      await stageStore.delete(stagedId);
    } finally {
      try {
        await unisourceHost.closeSession(stagedId);
      } on Object catch (error) {
        _logger?.warning(
          'Failed to close session during artifact deletion for "$stagedId": '
          '${_redactor.redactString(error.toString())}',
        );
      }
      try {
        unisourceHost.revokeStagedApproval(stagedId);
      } on Object catch (error) {
        _logger?.warning(
          'Failed to revoke staged approval during artifact deletion for '
          '"$stagedId": ${_redactor.redactString(error.toString())}',
        );
      }
      try {
        await unisourceHost.pruneArtifactCaches(stagedId);
      } on Object catch (error) {
        _logger?.warning(
          'Failed to prune artifact caches during artifact deletion for '
          '"$stagedId": ${_redactor.redactString(error.toString())}',
        );
      }
    }
  }

  Future<shelf.Response> _handleFetchCatalog(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final ecosystem = ArrRunnerRpcServer.requireString(json, 'ecosystem');
    final repositoryUrl = ArrRunnerRpcServer.requireString(
      json,
      'repositoryUrl',
    );
    final entries = await unisourceHost.fetchCatalog(
      ecosystem: ecosystem,
      repositoryUrl: repositoryUrl,
    );
    return ArrRunnerRpcServer.jsonResponse(<String, Object?>{
      'entries': entries,
    });
  }

  Future<shelf.Response> _handleBrowse(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = ArrRunnerRpcServer.requireString(json, 'stagedId');
    final query = ArrRunnerRpcServer.optionalString(json, 'query')?.trim();
    final rawMode =
        ArrRunnerRpcServer.optionalString(json, 'mode') ?? 'popular';
    final mode = _parseBrowseMode(rawMode);
    final listingId = ArrRunnerRpcServer.optionalString(json, 'listingId');
    final cursor = _resolveCursor(json);
    final limit = ArrRunnerRpcServer.optionalInt(json, 'limit')?.clamp(1, 200);
    final filters = _parseFilterValues(json['filters']);
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final page = await unisourceHost.withLeasedSession(
      stagedId,
      settings: settings,
      (session) async {
        final outcome = query != null && query.isNotEmpty
            ? await session.search(
                SearchRequest(query: query, cursor: cursor, filters: filters),
              )
            : await session.browse(
                BrowseRequest(
                  mode: mode,
                  listingId: listingId,
                  cursor: cursor,
                  filters: filters,
                ),
              );
        return _unwrapOutcome(outcome);
      },
    );
    return ArrRunnerRpcServer.jsonResponse(
      _serializeCatalogPage(page, limit: limit),
    );
  }

  Future<shelf.Response> _handleSearch(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = ArrRunnerRpcServer.requireString(json, 'stagedId');
    final query = ArrRunnerRpcServer.requireString(json, 'query');
    final cursor = _resolveCursor(json);
    final limit = ArrRunnerRpcServer.optionalInt(json, 'limit')?.clamp(1, 200);
    final filters = _parseFilterValues(json['filters']);
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final page = await unisourceHost.withLeasedSession(
      stagedId,
      settings: settings,
      (session) async => _unwrapOutcome(
        await session.search(
          SearchRequest(query: query, cursor: cursor, filters: filters),
        ),
      ),
    );
    return ArrRunnerRpcServer.jsonResponse(
      _serializeCatalogPage(page, limit: limit),
    );
  }

  Future<shelf.Response> _handleItem(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = ArrRunnerRpcServer.requireString(json, 'stagedId');
    final externalId = ArrRunnerRpcServer.requireString(json, 'externalId');
    final context = ArrRunnerRpcServer.optionalObjectMap(json, 'context');
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final payload = await unisourceHost.withLeasedSession(
      stagedId,
      settings: settings,
      (session) async {
        final itemRef = ItemRef(
          source: session.identity,
          itemId: externalId,
          settingsRevision: session.settingsRevision,
          contentKind: _primaryContentKind(session),
          context: context,
        );
        final snapshot = _unwrapOutcome(await session.fetchItem(itemRef));
        final metadata = snapshot.metadata;
        final detail = FulfillmentCatalogDetail(
          providerId: snapshot.ref.source.sourceId,
          externalId: snapshot.ref.itemId,
          canonicalUrl: metadata.url,
          title: metadata.title,
          creators: _mergeCreators(metadata.authors, metadata.artists),
          tags: metadata.tags,
          language: session.language,
          contentRating: metadata.contentRating.name,
          coverRef: metadata.coverUrl,
          description: metadata.description,
          unitCount: snapshot.units.length,
        );
        final chapters = snapshot.units
            .map(
              (unit) => <String, Object?>{
                'chapterId': unit.unitId,
                'sourceOrder': unit.sourceOrder,
                if (unit.title != null) 'title': unit.title,
                if (unit.unitNumber != null) 'chapterNumber': unit.unitNumber,
                if (unit.volumeNumber != null)
                  'volumeNumber': unit.volumeNumber,
                'scanlators': unit.creators,
                if (unit.language != null) 'language': unit.language,
                if (unit.dateUploaded != null)
                  'dateUploaded': unit.dateUploaded!.toUtc().toIso8601String(),
                if (unit.url != null) 'url': unit.url,
                'context': unit.context,
              },
            )
            .toList(growable: false);
        return <String, Object?>{
          'detail': detail.toJson(),
          'chapters': chapters,
          if (snapshot.ref.context.isNotEmpty) 'context': snapshot.ref.context,
        };
      },
    );
    return ArrRunnerRpcServer.jsonResponse(payload);
  }

  Future<shelf.Response> _handlePages(shelf.Request request) async {
    final json = await ArrRunnerRpcServer.readJsonBody(
      request,
      maxBytes: maxDefaultRequestBodyBytes,
    );
    final stagedId = ArrRunnerRpcServer.requireString(json, 'stagedId');
    final externalId = ArrRunnerRpcServer.requireString(json, 'externalId');
    final chapterId = ArrRunnerRpcServer.requireString(json, 'chapterId');
    final chapterTitle = ArrRunnerRpcServer.optionalString(
      json,
      'chapterTitle',
    );
    final chapterUrl = ArrRunnerRpcServer.optionalString(json, 'chapterUrl');
    final itemContext = ArrRunnerRpcServer.optionalObjectMap(
      json,
      'itemContext',
    );
    final chapterContext = ArrRunnerRpcServer.optionalObjectMap(
      json,
      'chapterContext',
    );
    final settings = ArrRunnerRpcServer.optionalObjectMap(json, 'settings');

    final payload = await unisourceHost.withLeasedSession(
      stagedId,
      settings: settings,
      (session) async {
        final itemRef = ItemRef(
          source: session.identity,
          itemId: externalId,
          settingsRevision: session.settingsRevision,
          contentKind: _primaryContentKind(session),
          context: itemContext,
        );
        final unit = ContentUnit(
          unitId: chapterId,
          sourceOrder: 0,
          title: chapterTitle,
          url: chapterUrl,
          context: chapterContext,
        );
        final content = _unwrapOutcome(
          await session.fetchUnitContent(itemRef, unit),
        );
        if (content is! PageListContent) {
          throw const UnsupportedMediaTypeError(
            'Selected unit content is not an image page list.',
          );
        }
        final pages = content.pages
            .map(
              (page) => <String, Object?>{
                'index': page.index,
                if (page.imageUrl != null) 'url': page.imageUrl,
                if (page.base64Data != null) 'base64Data': page.base64Data,
                'headers': page.headers,
              },
            )
            .toList(growable: false);
        return <String, Object?>{
          'pages': pages,
          if (content.warnings.isNotEmpty) 'warnings': content.warnings,
        };
      },
    );
    return ArrRunnerRpcServer.jsonResponse(payload);
  }

  static Map<String, Object?> _serializeCatalogPage(
    SearchPage page, {
    int? limit,
  }) {
    final truncated = limit != null && page.hits.length > limit;
    final visibleHits = truncated ? page.hits.take(limit) : page.hits;
    final items = visibleHits
        .map(
          (hit) => FulfillmentCatalogItem(
            providerId: hit.ref.source.sourceId,
            externalId: hit.ref.mangaId,
            canonicalUrl: hit.ref.context['url'] is String
                ? hit.ref.context['url'] as String
                : null,
            title: hit.title,
            creators: hit.authors,
            contentRating: ContentRatingLevel.unknown.name,
            coverRef: hit.coverUrl,
          ).toJson(),
        )
        .toList(growable: false);
    return <String, Object?>{
      'items': items,
      'hasMore': page.nextCursor != null || truncated,
      if (page.nextCursor != null) 'nextCursor': page.nextCursor,
      if (page.warnings.isNotEmpty) 'warnings': page.warnings,
    };
  }

  static T _unwrapOutcome<T>(SourceOutcome<T> outcome) => switch (outcome) {
    SourceSuccess<T>(:final T value) => value,
    SourceFailed<T>(:final SourceFailure failure) =>
      throw mapSourceFailureToDomainError(failure),
  };

  static ContentKind _primaryContentKind(UnisourceSession session) =>
      session.contentKinds.isEmpty
      ? ContentKind.manga
      : session.contentKinds.first;

  static List<String> _mergeCreators(
    List<String> authors,
    List<String> artists,
  ) {
    final merged = <String>[];
    final seen = <String>{};
    for (final creator in <String>[...authors, ...artists]) {
      if (seen.add(creator)) {
        merged.add(creator);
      }
    }
    return merged;
  }

  static BrowseMode _parseBrowseMode(String rawMode) {
    for (final mode in BrowseMode.values) {
      if (mode.name == rawMode) {
        return mode;
      }
    }
    throw ValidationError('Invalid browse mode: "$rawMode".');
  }

  static String? _resolveCursor(Map<String, Object?> json) {
    final explicitCursor = ArrRunnerRpcServer.optionalString(json, 'cursor');
    if (explicitCursor != null && explicitCursor.isNotEmpty) {
      return explicitCursor;
    }
    final page = ArrRunnerRpcServer.optionalInt(json, 'page');
    if (page == null) {
      return null;
    }
    if (page < 1) {
      throw const ValidationError('Field "page" must be >= 1.');
    }
    return '$page';
  }

  static List<FilterValue> _parseFilterValues(Object? raw) {
    if (raw == null) {
      return const <FilterValue>[];
    }
    if (raw is Map && raw.isEmpty) {
      return const <FilterValue>[];
    }
    if (raw is! List) {
      throw const ValidationError(
        'Field "filters" must be a list of filter objects.',
      );
    }
    final parsed = <FilterValue>[];
    for (final item in raw) {
      try {
        final map = requireStringKeyMap(item, 'filters');
        parsed.add(FilterValue.fromJson(map));
      } on Object catch (error) {
        throw ValidationError('Invalid filter entry: $error');
      }
    }
    return parsed;
  }
}
