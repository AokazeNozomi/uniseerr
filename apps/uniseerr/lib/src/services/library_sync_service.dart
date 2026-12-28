import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/jellyfin_client.dart';
import '../clients/komga_client.dart';
import '../clients/radarr_client.dart';
import '../clients/scryer_client.dart';
import '../clients/shoko_client.dart';
import '../clients/sonarr_client.dart';
import '../domain/adult_policy.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'cover_store.dart';
import 'integration_service.dart';
import 'portal_serializers.dart';

/// Proxied bonus extra asset file returned with safe headers.
@immutable
final class ProxiedExtraAsset {
  const ProxiedExtraAsset({
    required this.bytes,
    required this.contentType,
    required this.inline,
    required this.filename,
  });

  final Uint8List bytes;
  final String contentType;
  final bool inline;
  final String filename;
}

/// Pure-API ownership sync across connected media servers and fulfillment
/// instances, strictly filtered by [AdultPolicy] on reads and proxying
/// capability-gated Fulfillment actions and sandboxed extras safely.
class LibrarySyncService {
  static const int defaultMaxExtraFileBytes = 50 * 1024 * 1024;
  static const int _maxSyncPages = 200;

  LibrarySyncService({
    required this.database,
    required this.integrationService,
    required this.coverStore,
    this.httpClient,
    http.Client? extrasHttpClient,
    SecretRedactor? redactor,
    Logger? logger,
    DateTime Function()? clock,
    this.maxExtraFileBytes = defaultMaxExtraFileBytes,
  }) : _extrasHttpClient = extrasHttpClient ?? httpClient,
       redactor = redactor ?? SecretRedactor(),
       _logger = logger ?? Logger('uniseerr.library_sync'),
       _clock = clock ?? DateTime.now;

  final UniseerrDatabase database;
  final IntegrationService integrationService;
  final CoverStore coverStore;
  final http.Client? httpClient;
  final http.Client? _extrasHttpClient;
  final SecretRedactor redactor;
  final Logger _logger;
  final DateTime Function() _clock;
  final int maxExtraFileBytes;
  Future<Map<String, Object?>>? _inFlightSync;

  static const int defaultLibraryPageLimit = 100;
  static const int maxLibraryPageLimit = 200;

  /// Lists a paginated slice of synced library items filtered strictly by
  /// [AdultPolicy].
  Map<String, Object?> listLibrary({
    required bool serverAllowAdult,
    required bool userAllowAdult,
    MediaType? mediaType,
    String? instanceId,
    int limit = defaultLibraryPageLimit,
    int offset = 0,
  }) {
    if (limit < 1 || limit > maxLibraryPageLimit) {
      throw const ValidationError(
        'Query parameter "limit" must be an integer between 1 and $maxLibraryPageLimit.',
      );
    }
    if (offset < 0) {
      throw const ValidationError(
        'Query parameter "offset" must be a non-negative integer.',
      );
    }
    final allowAdult = AdultPolicy.effectiveAllowAdult(
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    while (true) {
      final total = database.countLibraryItems(
        allowAdult: allowAdult,
        mediaType: mediaType,
        instanceId: instanceId,
      );
      final items = database.listLibraryItems(
        allowAdult: allowAdult,
        mediaType: mediaType,
        instanceId: instanceId,
        limit: limit,
        offset: offset,
      );
      final visible = <Map<String, Object?>>[];
      var ratchetedAny = false;
      for (final item in items) {
        final effectiveIsAdult =
            item.isAdult || coverStore.isCanonicalMediaAdult(item.id);
        if (effectiveIsAdult && !item.isAdult) {
          database.ratchetLibraryItemAdult(item.id, now: _clock());
          coverStore.ratchetCanonicalMediaAdult(item.id);
          ratchetedAny = true;
        }
        if (!AdultPolicy.canView(
          isAdult: effectiveIsAdult,
          serverAllowAdult: serverAllowAdult,
          userAllowAdult: userAllowAdult,
        )) {
          continue;
        }
        final instance = item.instanceId != null
            ? database.getInstanceById(item.instanceId!)
            : null;
        final serialized = PortalSerializers.libraryItem(
          item,
          sourceInstanceName: instance?.name,
        );
        serialized['isAdult'] = effectiveIsAdult;
        visible.add(serialized);
      }
      if (!allowAdult && ratchetedAny) {
        continue;
      }
      return <String, Object?>{
        'items': visible,
        'total': total,
        'limit': limit,
        'offset': offset,
        'hasMore': (offset + items.length) < total,
      };
    }
  }

  /// Synchronizes ownership records over APIs from all enabled `jellyfin`,
  /// `komga`, `shoko`, `radarr`, `sonarr`, `whisparr`, `scryer`, `inkarr`, and
  /// `phonarr` instances. Concurrent calls share the active in-flight sync.
  Future<Map<String, Object?>> syncAll() {
    final existing = _inFlightSync;
    if (existing != null) {
      return existing;
    }
    final future = _runSyncAll();
    _inFlightSync = future;
    return future.whenComplete(() {
      if (identical(_inFlightSync, future)) {
        _inFlightSync = null;
      }
    });
  }

  Future<Map<String, Object?>> _runSyncAll() async {
    final enabledInstances = database.listInstances(enabled: true);
    final instanceResults = await Future.wait(
      enabledInstances.map((instance) async {
        try {
          final count = await _syncInstance(instance);
          return <String, Object?>{
            'instanceId': instance.id,
            'instanceName': instance.name,
            'kind': instance.kind.wireValue,
            'ok': true,
            'synced': count,
          };
        } on Object catch (error) {
          return <String, Object?>{
            'instanceId': instance.id,
            'instanceName': instance.name,
            'kind': instance.kind.wireValue,
            'ok': false,
            'synced': 0,
            'message': redactor.redactString(error.toString()),
          };
        }
      }),
    );
    var totalSynced = 0;
    for (final result in instanceResults) {
      totalSynced += result['synced'] as int? ?? 0;
    }
    return <String, Object?>{
      'synced': totalSynced,
      'instances': instanceResults,
    };
  }

  /// Executes a capability-gated Fulfillment action on a library item after
  /// enforcing [AdultPolicy].
  Future<Map<String, Object?>> runAction({
    required CanonicalMediaId mediaId,
    required String action,
    required Map<String, Object?> parameters,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final item = _requireVisibleLibraryItem(
      mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final instance = _requireFulfillmentInstance(item);
    final client = integrationService.createFulfillmentClient(instance);
    try {
      final result = await client.runLibraryAction(
        mediaId.externalId,
        action,
        parameters,
        providerId: mediaId.providerId,
      );
      if (action == 'lrc' && parameters['mode'] is String) {
        final latest = database.getLibraryItem(item.id) ?? item;
        final nextState = Map<String, Object?>.from(latest.capabilitiesState)
          ..['lrcMode'] = parameters['mode'];
        _upsertSyncedItem(
          id: latest.id,
          canonicalIds: latest.canonicalIds,
          title: latest.title,
          subtitle: latest.subtitle,
          isAdult: latest.isAdult,
          instanceId: latest.instanceId,
          playbackUrl: latest.playbackUrl,
          coverRef: latest.coverRef,
          capabilitiesState: nextState,
        );
      }
      return result.toJson();
    } finally {
      client.close();
    }
  }

  /// Lists extras metadata for a visible library item via its owning
  /// Fulfillment instance.
  Future<List<Map<String, Object?>>> listExtras({
    required CanonicalMediaId mediaId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final item = _requireVisibleLibraryItem(
      mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final instance = _requireFulfillmentInstance(item);
    final client = ServiceHttpClient(
      baseUrl: instance.baseUrl,
      serviceName: instance.name,
      httpClient: _extrasHttpClient,
      redactor: redactor,
      maxResponseBytes: maxExtraFileBytes,
    );
    try {
      final decoded = await client.sendJson(
        'GET',
        '/api/v1/library/${Uri.encodeComponent(mediaId.externalId)}/extras',
        queryParameters: <String, Object?>{'providerId': mediaId.providerId},
        headers: <String, String>{'x-api-key': instance.apiKey ?? ''},
      );
      final rawList = decoded is List
          ? decoded
          : (decoded is Map && decoded['items'] is List
                ? decoded['items'] as List
                : const <Object?>[]);
      final assets = <Map<String, Object?>>[];
      for (final entry in rawList) {
        if (entry is! Map) {
          continue;
        }
        final map = Map<String, Object?>.from(entry);
        final assetId = map['id'] is String ? map['id'] as String : '';
        if (assetId.isEmpty) {
          continue;
        }
        final proxyUrl =
            '/api/v1/library/${Uri.encodeComponent(mediaId.mediaType.wireValue)}'
            '/${Uri.encodeComponent(mediaId.providerId)}'
            '/${Uri.encodeComponent(mediaId.externalId)}'
            '/extras/file?id=${Uri.encodeQueryComponent(assetId)}';
        assets.add(<String, Object?>{
          'id': assetId,
          'title': (map['title'] as String?) ?? assetId,
          'kind': (map['kind'] as String?) ?? 'file',
          'url': proxyUrl,
          if (map['mimeType'] is String) 'mimeType': map['mimeType'],
        });
      }
      return assets;
    } finally {
      client.close();
    }
  }

  /// Proxies a bonus extra asset file strictly enforcing [AdultPolicy],
  /// raster-only inline rendering (all other types forced as attachment), and
  /// safe filename sanitization.
  Future<ProxiedExtraAsset> fetchExtraFile({
    required CanonicalMediaId mediaId,
    required String assetId,
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) async {
    final trimmedAssetId = assetId.trim();
    if (trimmedAssetId.isEmpty ||
        trimmedAssetId.contains('..') ||
        trimmedAssetId.contains('/') ||
        trimmedAssetId.contains(r'\')) {
      throw const ValidationError('Invalid extra asset identifier.');
    }
    final item = _requireVisibleLibraryItem(
      mediaId,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    );
    final instance = _requireFulfillmentInstance(item);
    final client = ServiceHttpClient(
      baseUrl: instance.baseUrl,
      serviceName: instance.name,
      httpClient: _extrasHttpClient,
      redactor: redactor,
      maxResponseBytes: maxExtraFileBytes,
    );
    try {
      final uri = client.buildUri(
        '/api/v1/library/${Uri.encodeComponent(mediaId.externalId)}/extras/file',
        queryParameters: <String, Object?>{
          'id': trimmedAssetId,
          'providerId': mediaId.providerId,
        },
      );
      final request = http.Request('GET', uri)
        ..headers['x-api-key'] = instance.apiKey ?? '';
      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw client.mapHttpError(response.statusCode, response.body);
      }
      if (response.bodyBytes.length > maxExtraFileBytes) {
        throw const UpstreamError('Extra asset exceeds maximum allowed size.');
      }
      final bytes = response.bodyBytes;
      final detectedRaster = detectRasterImage(bytes)?.mimeType;
      final safeFilename = _sanitizeFilename(trimmedAssetId);
      if (detectedRaster != null) {
        return ProxiedExtraAsset(
          bytes: bytes,
          contentType: detectedRaster,
          inline: true,
          filename: safeFilename,
        );
      }
      return ProxiedExtraAsset(
        bytes: bytes,
        contentType: 'application/octet-stream',
        inline: false,
        filename: safeFilename,
      );
    } finally {
      client.close();
    }
  }

  /// Parses an encoded composite key (`mediaType:providerId:externalId`).
  static CanonicalMediaId parseCompositeKey(String rawKey) {
    final String decoded;
    try {
      decoded = Uri.decodeComponent(rawKey).trim();
    } on ArgumentError {
      throw const ValidationError(
        'Library item ID contains invalid URL encoding.',
      );
    } on FormatException {
      throw const ValidationError(
        'Library item ID contains invalid URL encoding.',
      );
    }
    final parts = decoded.split(':');
    if (parts.length < 3) {
      throw const ValidationError(
        'Library item ID must use format mediaType:providerId:externalId.',
      );
    }
    return CanonicalMediaId(
      mediaType: PortalSerializers.parseMediaType(parts[0]),
      providerId: parts[1].trim().toLowerCase(),
      externalId: parts.sublist(2).join(':').trim(),
    );
  }

  Future<int> _syncInstance(ServiceInstanceRecord instance) {
    final apiKey = instance.apiKey ?? '';
    return switch (instance.kind) {
      ServiceInstanceKind.radarr => _syncRadarr(instance, apiKey),
      ServiceInstanceKind.sonarr ||
      ServiceInstanceKind.whisparr => _syncSonarr(instance, apiKey),
      ServiceInstanceKind.scryer => _syncScryer(instance, apiKey),
      ServiceInstanceKind.jellyfin => _syncJellyfin(instance, apiKey),
      ServiceInstanceKind.komga => _syncKomga(instance, apiKey),
      ServiceInstanceKind.shoko => _syncShoko(instance, apiKey),
      ServiceInstanceKind.inkarr ||
      ServiceInstanceKind.phonarr => _syncFulfillment(instance),
    };
  }

  /// Fetches paginated batches sequentially and applies [onItem] until a page
  /// returns fewer than [pageSize] items or [_maxSyncPages] is reached.
  Future<int> collectPaginatedItems<T>({
    required int pageSize,
    int startPage = 0,
    required Future<List<T>> Function(int page, int pageSize) fetchPage,
    required bool Function(T item) onItem,
  }) async {
    var synced = 0;
    for (var offset = 0; offset < _maxSyncPages; offset += 1) {
      final page = startPage + offset;
      final items = await fetchPage(page, pageSize);
      for (final item in items) {
        if (onItem(item)) {
          synced += 1;
        }
      }
      if (items.length < pageSize) {
        break;
      }
    }
    return synced;
  }

  Future<int> _syncRadarr(ServiceInstanceRecord instance, String apiKey) async {
    final client = RadarrClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final movies = await client.getMovies();
      var count = 0;
      for (final movie in movies) {
        if (!movie.hasFile || movie.tmdbId <= 0) {
          continue;
        }
        final imdbId = normalizeOptionalText(movie.imdbId);
        if (_tryUpsertSyncedItem(
          id: CanonicalMediaId(
            mediaType: MediaType.movie,
            providerId: 'tmdb',
            externalId: '${movie.tmdbId}',
          ),
          canonicalIds: <String, String>{
            'tmdb': '${movie.tmdbId}',
            'imdb': ?imdbId,
          },
          title: movie.title,
          isAdult: instance.isAdult,
          instanceId: instance.id,
        )) {
          count += 1;
        }
      }
      return count;
    } finally {
      client.close();
    }
  }

  Future<int> _syncSonarr(ServiceInstanceRecord instance, String apiKey) async {
    final client = SonarrClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      serviceName: instance.kind == ServiceInstanceKind.whisparr
          ? 'Whisparr'
          : 'Sonarr',
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final seriesList = await client.getSeries();
      var count = 0;
      for (final series in seriesList) {
        if (!series.hasFiles || series.tvdbId <= 0) {
          continue;
        }
        final isAnime = series.seriesType?.toLowerCase() == 'anime';
        final imdbId = normalizeOptionalText(series.imdbId);
        if (_tryUpsertSyncedItem(
          id: CanonicalMediaId(
            mediaType: isAnime ? MediaType.anime : MediaType.tv,
            providerId: 'tvdb',
            externalId: '${series.tvdbId}',
          ),
          canonicalIds: <String, String>{
            'tvdb': '${series.tvdbId}',
            if (series.tmdbId != null) 'tmdb': '${series.tmdbId}',
            'imdb': ?imdbId,
          },
          title: series.title,
          isAdult:
              instance.isAdult || instance.kind == ServiceInstanceKind.whisparr,
          instanceId: instance.id,
        )) {
          count += 1;
        }
      }
      return count;
    } finally {
      client.close();
    }
  }

  Future<int> _syncScryer(ServiceInstanceRecord instance, String apiKey) async {
    final client = ScryerClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final titles = await client.getTitles();
      var count = 0;
      for (final title in titles) {
        final mediaType = switch (title.facet.toLowerCase()) {
          'movie' => MediaType.movie,
          'anime' => MediaType.anime,
          _ => MediaType.tv,
        };
        final anilistId = normalizeOptionalText(title.anilistId);
        final tmdbId = normalizeOptionalText(title.tmdbId);
        final tvdbId = normalizeOptionalText(title.tvdbId);
        final malId = normalizeOptionalText(title.malId);
        final providerId = anilistId != null
            ? 'anilist'
            : (tmdbId != null ? 'tmdb' : 'scryer');
        final externalId = anilistId ?? tmdbId ?? title.id;
        if (_tryUpsertSyncedItem(
          id: CanonicalMediaId(
            mediaType: mediaType,
            providerId: providerId,
            externalId: externalId,
          ),
          canonicalIds: <String, String>{
            'tmdb': ?tmdbId,
            'tvdb': ?tvdbId,
            'anilist': ?anilistId,
            'mal': ?malId,
          },
          title: title.name,
          isAdult: instance.isAdult,
          instanceId: instance.id,
        )) {
          count += 1;
        }
      }
      return count;
    } finally {
      client.close();
    }
  }

  Future<int> _syncJellyfin(
    ServiceInstanceRecord instance,
    String apiKey,
  ) async {
    final client = JellyfinClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      publicUrl: instance.publicUrl,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      return await collectPaginatedItems<JellyfinItem>(
        pageSize: 500,
        fetchPage: (page, size) =>
            client.listItems(startIndex: page * size, limit: size),
        onItem: (item) {
          final mediaType = item.type.toLowerCase() == 'movie'
              ? MediaType.movie
              : MediaType.tv;
          final tmdbId = normalizeOptionalText(item.providerIds['tmdb']);
          final tvdbId = normalizeOptionalText(item.providerIds['tvdb']);
          final providerId = tmdbId != null
              ? 'tmdb'
              : (tvdbId != null ? 'tvdb' : 'jellyfin');
          final externalId = tmdbId ?? tvdbId ?? item.id;
          return _tryUpsertSyncedItem(
            id: CanonicalMediaId(
              mediaType: mediaType,
              providerId: providerId,
              externalId: externalId,
            ),
            canonicalIds: item.providerIds,
            title: item.name,
            isAdult: instance.isAdult,
            instanceId: instance.id,
            playbackUrl: item.playbackUrl,
          );
        },
      );
    } finally {
      client.close();
    }
  }

  Future<int> _syncKomga(ServiceInstanceRecord instance, String apiKey) async {
    final client = KomgaClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      publicUrl: instance.publicUrl,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      return await collectPaginatedItems<KomgaSeries>(
        pageSize: 200,
        fetchPage: (page, size) => client.listSeries(page: page, size: size),
        onItem: (series) {
          final hasAdultTag = series.tags.any(AdultPolicy.isAdultRating);
          return _tryUpsertSyncedItem(
            id: CanonicalMediaId(
              mediaType: MediaType.manga,
              providerId: 'komga',
              externalId: series.id,
            ),
            canonicalIds: series.links,
            title: series.name,
            isAdult: instance.isAdult || hasAdultTag,
            instanceId: instance.id,
            playbackUrl: series.playbackUrl,
          );
        },
      );
    } finally {
      client.close();
    }
  }

  Future<int> _syncShoko(ServiceInstanceRecord instance, String apiKey) async {
    final client = ShokoClient(
      baseUrl: instance.baseUrl,
      apiKey: apiKey,
      publicUrl: instance.publicUrl,
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      return await collectPaginatedItems<ShokoSeries>(
        pageSize: 100,
        startPage: 1,
        fetchPage: (page, size) =>
            client.listSeries(page: page, pageSize: size),
        onItem: (series) {
          final providerId = series.anidbId != null ? 'anidb' : 'shoko';
          final externalId = series.anidbId != null
              ? '${series.anidbId}'
              : '${series.id}';
          return _tryUpsertSyncedItem(
            id: CanonicalMediaId(
              mediaType: MediaType.anime,
              providerId: providerId,
              externalId: externalId,
            ),
            canonicalIds: <String, String>{
              if (series.anidbId != null) 'anidb': '${series.anidbId}',
              if (series.tvdbIds.isNotEmpty) 'tvdb': '${series.tvdbIds.first}',
            },
            title: series.name,
            isAdult: instance.isAdult,
            instanceId: instance.id,
            playbackUrl: series.playbackUrl,
          );
        },
      );
    } finally {
      client.close();
    }
  }

  Future<int> _syncFulfillment(ServiceInstanceRecord instance) async {
    final client = integrationService.createFulfillmentClient(instance);
    try {
      final mediaType = instance.kind == ServiceInstanceKind.phonarr
          ? MediaType.audio
          : MediaType.manga;
      return await collectPaginatedItems<FulfillmentLibraryItem>(
        pageSize: 200,
        startPage: 1,
        fetchPage: (page, size) => client.listLibrary(page: page, limit: size),
        onItem: (item) => _tryUpsertSyncedItem(
          id: CanonicalMediaId(
            mediaType: mediaType,
            providerId: item.providerId.toLowerCase(),
            externalId: item.externalId,
          ),
          canonicalIds: item.canonicalIds,
          title: item.title,
          subtitle: item.subtitle,
          isAdult: instance.isAdult || item.isAdult,
          instanceId: instance.id,
          capabilitiesState: item.capabilitiesState,
        ),
      );
    } finally {
      client.close();
    }
  }

  bool _tryUpsertSyncedItem({
    required CanonicalMediaId id,
    Map<String, String> canonicalIds = const <String, String>{},
    required String title,
    String? subtitle,
    required bool isAdult,
    String? instanceId,
    String? playbackUrl,
    String? coverRef,
    Map<String, Object?> capabilitiesState = const <String, Object?>{},
  }) {
    if (title.trim().isEmpty ||
        id.providerId.trim().isEmpty ||
        id.externalId.trim().isEmpty) {
      _logger.warning(
        'Skipping malformed library item from instance=${instanceId ?? 'unknown'} '
        '(provider="${id.providerId}", externalId="${id.externalId}", '
        'emptyTitle=${title.trim().isEmpty}).',
      );
      return false;
    }
    _upsertSyncedItem(
      id: CanonicalMediaId(
        mediaType: id.mediaType,
        providerId: id.providerId.trim().toLowerCase(),
        externalId: id.externalId.trim(),
      ),
      canonicalIds: canonicalIds,
      title: title,
      subtitle: subtitle,
      isAdult: isAdult,
      instanceId: instanceId,
      playbackUrl: playbackUrl,
      coverRef: coverRef,
      capabilitiesState: capabilitiesState,
    );
    return true;
  }

  void _upsertSyncedItem({
    required CanonicalMediaId id,
    Map<String, String> canonicalIds = const <String, String>{},
    required String title,
    String? subtitle,
    required bool isAdult,
    String? instanceId,
    String? playbackUrl,
    String? coverRef,
    Map<String, Object?> capabilitiesState = const <String, Object?>{},
  }) {
    final effectiveIsAdult = isAdult || coverStore.isCanonicalMediaAdult(id);
    database.upsertLibraryItem(
      id: id,
      canonicalIds: canonicalIds,
      title: title,
      subtitle: subtitle,
      isAdult: effectiveIsAdult,
      instanceId: instanceId,
      playbackUrl: playbackUrl,
      coverRef: coverRef,
      capabilitiesState: capabilitiesState,
      updatedAt: _clock(),
    );
    if (effectiveIsAdult) {
      coverStore.ratchetCanonicalMediaAdult(id);
    }
  }

  LibraryItemRecord _requireVisibleLibraryItem(
    CanonicalMediaId mediaId, {
    required bool serverAllowAdult,
    required bool userAllowAdult,
  }) {
    final item = database.getLibraryItem(mediaId);
    if (item == null) {
      throw NotFoundError('Library item "${mediaId.key}" was not found.');
    }
    final effectiveIsAdult =
        item.isAdult || coverStore.isCanonicalMediaAdult(item.id);
    var ratcheted = false;
    if (effectiveIsAdult && !item.isAdult) {
      database.ratchetLibraryItemAdult(item.id, now: _clock());
      coverStore.ratchetCanonicalMediaAdult(item.id);
      ratcheted = true;
    }
    if (!AdultPolicy.canView(
      isAdult: effectiveIsAdult,
      serverAllowAdult: serverAllowAdult,
      userAllowAdult: userAllowAdult,
    )) {
      throw const ForbiddenError(
        'Adult content is disabled for this account.',
        code: 'adult_policy_denied',
      );
    }
    return ratcheted ? (database.getLibraryItem(mediaId) ?? item) : item;
  }

  ServiceInstanceRecord _requireFulfillmentInstance(LibraryItemRecord item) {
    final instanceId = item.instanceId;
    if (instanceId != null && instanceId.isNotEmpty) {
      final candidate = database.getInstanceById(instanceId);
      if (candidate != null &&
          candidate.enabled &&
          (candidate.kind == ServiceInstanceKind.inkarr ||
              candidate.kind == ServiceInstanceKind.phonarr)) {
        return candidate;
      }
    }
    final ServiceInstanceKind fallbackKind;
    if (item.mediaType == MediaType.audio) {
      fallbackKind = ServiceInstanceKind.phonarr;
    } else if (item.mediaType == MediaType.manga) {
      fallbackKind = ServiceInstanceKind.inkarr;
    } else {
      throw const ValidationError(
        'Fulfillment actions are only supported for manga and audio library items.',
      );
    }
    final fallback = integrationService.selectPreferredInstance(
      fallbackKind,
      isAdult: item.isAdult,
    );
    if (fallback == null) {
      throw ServiceUnavailableError(
        'No enabled ${fallbackKind.wireValue} instance is configured for "${item.id.key}".',
      );
    }
    return fallback;
  }

  static String _sanitizeFilename(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return cleaned.isEmpty ? 'extra.bin' : cleaned;
  }
}
