import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/arr_v3_client.dart';
import '../clients/radarr_client.dart';
import '../clients/scryer_client.dart';
import '../clients/sonarr_client.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'integration_service.dart';
import 'request_payload_parser.dart';
import 'request_reconciler.dart';

/// Handles target instance selection and outbound request/translation dispatch
/// across Radarr v3, Sonarr v3 / Whisparr v3, Scryer GraphQL, and Fulfillment
/// Protocol v1 services (Inkarr/Phonarr).
final class RequestDispatcher {
  const RequestDispatcher({
    required this.database,
    required this.integrationService,
    required this.httpClient,
    required this.redactor,
    required this.clock,
  });

  final UniseerrDatabase database;
  final IntegrationService integrationService;
  final http.Client? httpClient;
  final SecretRedactor redactor;
  final DateTime Function() clock;

  static void validateTargetInstance(
    ServiceInstanceRecord instance,
    MediaType mediaType,
  ) {
    if (instance.kind == ServiceInstanceKind.jellyfin ||
        instance.kind == ServiceInstanceKind.komga ||
        instance.kind == ServiceInstanceKind.shoko) {
      throw ValidationError(
        'Read-only media server "${instance.kind.wireValue}" cannot accept requests.',
      );
    }
    if (!instance.mediaTypes.contains(mediaType)) {
      throw ValidationError(
        'Service instance "${instance.id}" does not support media type "${mediaType.wireValue}".',
      );
    }
  }

  /// Selects the target enabled acquisition instance for [request], honoring
  /// explicit [requestedInstanceId] when present.
  ServiceInstanceRecord? selectDispatchInstance(
    MediaRequestRecord request, {
    String? requestedInstanceId,
  }) {
    if (requestedInstanceId != null && requestedInstanceId.trim().isNotEmpty) {
      final candidate = database.instances.getInstanceById(
        requestedInstanceId.trim(),
      );
      if (candidate == null || !candidate.enabled) {
        throw NotFoundError(
          'Target instance "$requestedInstanceId" was not found or is disabled.',
        );
      }
      return candidate;
    }

    final is4k = request.options['is4k'] == true;
    switch (request.mediaType) {
      case MediaType.movie:
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.radarr,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            );
      case MediaType.tv:
        if (request.isAdult) {
          return integrationService.selectPreferredInstance(
                ServiceInstanceKind.whisparr,
                isAdult: true,
                is4k: is4k,
                mediaType: request.mediaType,
              ) ??
              integrationService.selectPreferredInstance(
                ServiceInstanceKind.sonarr,
                isAdult: true,
                is4k: is4k,
                mediaType: request.mediaType,
              ) ??
              integrationService.selectPreferredInstance(
                ServiceInstanceKind.scryer,
                isAdult: true,
                is4k: is4k,
                mediaType: request.mediaType,
              );
        }
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.sonarr,
              isAdult: false,
              is4k: is4k,
              mediaType: request.mediaType,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: false,
              is4k: is4k,
              mediaType: request.mediaType,
            );
      case MediaType.anime:
        return integrationService.selectPreferredInstance(
              ServiceInstanceKind.scryer,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            ) ??
            integrationService.selectPreferredInstance(
              ServiceInstanceKind.sonarr,
              isAdult: request.isAdult,
              is4k: is4k,
              mediaType: request.mediaType,
            );
      case MediaType.manga:
        return integrationService.selectPreferredInstance(
          ServiceInstanceKind.inkarr,
          isAdult: request.isAdult,
          is4k: is4k,
          mediaType: request.mediaType,
        );
      case MediaType.audio:
        return integrationService.selectPreferredInstance(
          ServiceInstanceKind.phonarr,
          isAdult: request.isAdult,
          is4k: is4k,
          mediaType: request.mediaType,
        );
    }
  }

  /// Dispatches [request] to its resolved target instance and persists the
  /// resulting transition monotonically.
  Future<MediaRequestRecord> dispatchRequest(
    MediaRequestRecord request, {
    required String requesterUsername,
    String? requestedInstanceId,
  }) async {
    final instance = selectDispatchInstance(
      request,
      requestedInstanceId: requestedInstanceId,
    );
    if (instance == null) {
      return database.requests.updateMediaRequest(
        request.id,
        status: RequestStatus.approved,
        stage: 'approved',
        message: 'No enabled matching service instance is configured.',
        now: clock(),
      );
    }

    try {
      if (request.options['translateOnly'] == true) {
        final job = await dispatchTranslationOnly(
          request,
          instance,
          requesterUsername: requesterUsername,
        );
        if (job != null) {
          final nextStatus = RequestReconciler.parseFulfillmentStatus(
            job.status,
          );
          final normalizedMessage = normalizeOptionalText(job.message);
          final normalizedError = normalizeOptionalText(job.error);
          return database.requests.transitionIfAccepted(
                request.id,
                predicate: (current) =>
                    RequestReconciler.acceptsFulfillmentUpdate(
                      current,
                      nextStatus,
                      job.progressPercent,
                    ) &&
                    (current.remoteRequestId == null ||
                        current.remoteRequestId == job.remoteRequestId),
                status: nextStatus,
                fulfillmentInstanceId: instance.id,
                remoteRequestId: normalizeOptionalText(job.remoteRequestId),
                progressPercent: job.progressPercent,
                stage: normalizeOptionalText(job.stage),
                message: normalizedMessage,
                clearMessage: normalizedMessage == null,
                error: normalizedError,
                clearError: normalizedError == null,
                now: clock(),
              ) ??
              database.requests.getMediaRequestById(request.id) ??
              request;
        }
        return database.requests.transitionIfAccepted(
              request.id,
              predicate: (current) =>
                  RequestReconciler.acceptsFulfillmentUpdate(
                    current,
                    RequestStatus.available,
                    100,
                  ),
              status: RequestStatus.available,
              fulfillmentInstanceId: instance.id,
              progressPercent: 100,
              stage: 'translation_requested',
              message: 'KeigoSub translation requested via ${instance.name}.',
              clearError: true,
              now: clock(),
            ) ??
            database.requests.getMediaRequestById(request.id) ??
            request;
      }
      switch (instance.kind) {
        case ServiceInstanceKind.radarr:
          return await _dispatchRadarr(request, instance);
        case ServiceInstanceKind.sonarr:
        case ServiceInstanceKind.whisparr:
          return await _dispatchSonarr(request, instance);
        case ServiceInstanceKind.scryer:
          return await _dispatchScryer(request, instance);
        case ServiceInstanceKind.inkarr:
        case ServiceInstanceKind.phonarr:
          return await _dispatchFulfillment(
            request,
            instance,
            requesterUsername: requesterUsername,
          );
        case ServiceInstanceKind.jellyfin:
        case ServiceInstanceKind.komga:
        case ServiceInstanceKind.shoko:
          return database.requests.transitionIfAccepted(
                request.id,
                predicate: (current) =>
                    RequestReconciler.acceptsFulfillmentUpdate(
                      current,
                      RequestStatus.failed,
                      current.progressPercent,
                    ),
                status: RequestStatus.failed,
                stage: 'failed',
                clearMessage: true,
                error:
                    'Read-only media server "${instance.kind.wireValue}" cannot accept requests.',
                now: clock(),
              ) ??
              database.requests.getMediaRequestById(request.id) ??
              request;
      }
    } on Object catch (error) {
      return database.requests.transitionIfAccepted(
            request.id,
            predicate: (current) => RequestReconciler.acceptsFulfillmentUpdate(
              current,
              RequestStatus.failed,
              current.progressPercent,
            ),
            status: RequestStatus.failed,
            fulfillmentInstanceId: instance.id,
            stage: 'failed',
            clearMessage: true,
            error: redactor.redactString(error.toString()),
            now: clock(),
          ) ??
          database.requests.getMediaRequestById(request.id) ??
          request;
    }
  }

  Future<FulfillmentJobStatus?> dispatchTranslationOnly(
    MediaRequestRecord request,
    ServiceInstanceRecord instance, {
    required String requesterUsername,
  }) async {
    switch (instance.kind) {
      case ServiceInstanceKind.radarr:
        final movieId = request.remoteRequestId != null
            ? int.tryParse(request.remoteRequestId!)
            : null;
        final tmdbId =
            (request.providerId == 'tmdb'
                ? int.tryParse(request.externalId)
                : null) ??
            RequestPayloadParser.extractNumericExternalId(
              request.options,
              'tmdbId',
            );
        final client = RadarrClient(
          baseUrl: instance.baseUrl,
          apiKey: instance.apiKey ?? '',
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          await client.addTagToMovie(
            movieId: movieId,
            tmdbId: tmdbId,
            tagLabel: 'keigosub',
          );
          return null;
        } finally {
          client.close();
        }
      case ServiceInstanceKind.sonarr:
      case ServiceInstanceKind.whisparr:
        final seriesId = request.remoteRequestId != null
            ? int.tryParse(request.remoteRequestId!)
            : null;
        final tvdbId =
            RequestPayloadParser.extractNumericExternalId(
              request.options,
              'tvdbId',
            ) ??
            (request.providerId == 'tvdb'
                ? int.tryParse(request.externalId)
                : null);
        final client = SonarrClient(
          baseUrl: instance.baseUrl,
          apiKey: instance.apiKey ?? '',
          serviceName: instance.kind == ServiceInstanceKind.whisparr
              ? 'Whisparr'
              : 'Sonarr',
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          await client.addTagToSeries(
            seriesId: seriesId,
            tvdbId: tvdbId,
            tagLabel: 'keigosub',
          );
          return null;
        } finally {
          client.close();
        }
      case ServiceInstanceKind.scryer:
        final client = ScryerClient(
          baseUrl: instance.baseUrl,
          apiKey: instance.apiKey ?? '',
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          var titleId = normalizeOptionalText(request.remoteRequestId);
          if (titleId == null) {
            final facet = switch (request.mediaType) {
              MediaType.movie => 'movie',
              MediaType.anime => 'anime',
              _ => 'series',
            };
            final existing = await client.findTitleByExternalIds(
              anilistId: request.providerId == 'anilist'
                  ? request.externalId
                  : RequestPayloadParser.extractStringExternalId(
                      request.options,
                      'anilistId',
                    ),
              tmdbId: request.providerId == 'tmdb'
                  ? request.externalId
                  : RequestPayloadParser.extractStringExternalId(
                      request.options,
                      'tmdbId',
                    ),
              tvdbId: RequestPayloadParser.extractStringExternalId(
                request.options,
                'tvdbId',
              ),
              imdbId: RequestPayloadParser.extractStringExternalId(
                request.options,
                'imdbId',
              ),
              facet: facet,
            );
            titleId = existing?.id;
          }
          if (titleId == null || titleId.isEmpty) {
            throw const NotFoundError(
              'Scryer title was not found for translation.',
            );
          }
          await client.addTagToTitle(titleId: titleId, tag: 'keigosub');
          return null;
        } finally {
          client.close();
        }
      case ServiceInstanceKind.inkarr:
      case ServiceInstanceKind.phonarr:
        final client = integrationService.createFulfillmentClient(instance);
        try {
          final outboundOptions = <String, Object?>{
            for (final key in RequestPayloadParser.fulfillmentOptionAllowlist)
              if (request.options[key] != null) key: request.options[key],
            'translateOnly': true,
            if (request.remoteRequestId != null &&
                request.remoteRequestId!.isNotEmpty)
              'targetRemoteRequestId': request.remoteRequestId,
          };
          final rawSourceUrl = request.options['sourceUrl'];
          final sourceUrl = rawSourceUrl is String && rawSourceUrl.isNotEmpty
              ? rawSourceUrl
              : null;
          return await client.createRequest(
            FulfillmentRequestPayload(
              externalId: request.externalId,
              providerId: request.providerId,
              sourceUrl: sourceUrl,
              title: request.title,
              isAdult: request.isAdult,
              translate: true,
              requestedBy: requesterUsername,
              requestedByUserId: request.requestedByUserId,
              uniseerrRequestId: request.id,
              options: outboundOptions,
            ),
          );
        } finally {
          client.close();
        }
      case ServiceInstanceKind.jellyfin:
      case ServiceInstanceKind.komga:
      case ServiceInstanceKind.shoko:
        throw ValidationError(
          'Read-only media server "${instance.kind.wireValue}" cannot accept translation requests.',
        );
    }
  }

  Future<MediaRequestRecord> _dispatchRadarr(
    MediaRequestRecord request,
    ServiceInstanceRecord instance,
  ) async {
    final tmdbId =
        (request.providerId == 'tmdb'
            ? int.tryParse(request.externalId)
            : null) ??
        RequestPayloadParser.extractNumericExternalId(
          request.options,
          'tmdbId',
        );
    if (tmdbId == null) {
      throw const ValidationError(
        'Radarr dispatch requires a numeric TMDB externalId.',
      );
    }
    final client = RadarrClient(
      baseUrl: instance.baseUrl,
      apiKey: instance.apiKey ?? '',
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final (rootFolder, profileId) = await _resolveArrDefaults(
        instance,
        request,
        client,
      );
      final tagIds = <int>[];
      for (final label in RequestPayloadParser.mergeTags(instance, request)) {
        final id = await client.ensureTag(label);
        if (!tagIds.contains(id)) {
          tagIds.add(id);
        }
      }
      final added = await client.addMovie(
        tmdbId: tmdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
        tags: tagIds,
      );
      return _markSubmitted(
        request,
        instance,
        remoteRequestId: '${added.id}',
        progressPercent: 10,
        stage: 'submitted',
      );
    } finally {
      client.close();
    }
  }

  Future<MediaRequestRecord> _dispatchSonarr(
    MediaRequestRecord request,
    ServiceInstanceRecord instance,
  ) async {
    final tvdbId =
        RequestPayloadParser.extractNumericExternalId(
          request.options,
          'tvdbId',
        ) ??
        (request.providerId == 'tvdb'
            ? int.tryParse(request.externalId)
            : null);
    if (tvdbId == null) {
      throw ValidationError(
        'Sonarr dispatch requires a numeric tvdbId (not available for this ${request.providerId} item).',
      );
    }
    final client = SonarrClient(
      baseUrl: instance.baseUrl,
      apiKey: instance.apiKey ?? '',
      serviceName: instance.kind == ServiceInstanceKind.whisparr
          ? 'Whisparr'
          : 'Sonarr',
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final requestedSeasons = RequestPayloadParser.readRequestedSeasons(
        request.options,
      );
      final rawMonitorType = request.options['monitorType'];
      final monitorType = rawMonitorType is String ? rawMonitorType : null;
      final monitorMode = RequestPayloadParser.mapSonarrMonitorMode(
        monitorType,
        hasSpecificSeasons: requestedSeasons != null,
      );
      final existing = await client.findSeriesByTvdbId(tvdbId);
      if (existing != null) {
        final existingId = existing['id'];
        if (existingId is! int || existingId <= 0) {
          throw const UpstreamError(
            'Sonarr returned an existing series without a valid id.',
          );
        }
        final updatedPayload = Map<String, Object?>.from(existing);
        final rawExistingSeasons = existing['seasons'];
        final updatedSeasons = <Map<String, Object?>>[
          if (rawExistingSeasons is List)
            for (final entry in rawExistingSeasons)
              if (entry is Map) Map<String, Object?>.from(entry),
        ];
        final seasonsToSearch = <int>[];
        if (requestedSeasons != null) {
          for (final seasonNumber in requestedSeasons) {
            final index = updatedSeasons.indexWhere(
              (season) => season['seasonNumber'] == seasonNumber,
            );
            if (index >= 0) {
              updatedSeasons[index] = <String, Object?>{
                ...updatedSeasons[index],
                'monitored': true,
              };
            } else {
              updatedSeasons.add(<String, Object?>{
                'seasonNumber': seasonNumber,
                'monitored': true,
              });
            }
            seasonsToSearch.add(seasonNumber);
          }
        } else {
          for (var index = 0; index < updatedSeasons.length; index += 1) {
            final seasonNumber = updatedSeasons[index]['seasonNumber'];
            if (seasonNumber is int && seasonNumber > 0) {
              final wasMonitored = updatedSeasons[index]['monitored'] == true;
              updatedSeasons[index] = <String, Object?>{
                ...updatedSeasons[index],
                'monitored': true,
              };
              if (!wasMonitored) {
                seasonsToSearch.add(seasonNumber);
              }
            }
          }
        }
        updatedPayload['seasons'] = updatedSeasons;
        final existingTagIds = <int>[
          if (existing['tags'] is List)
            for (final entry in existing['tags'] as List)
              if (entry is int && entry > 0) entry,
        ];
        final mergedTagIds = <int>[...existingTagIds];
        for (final label in RequestPayloadParser.mergeTags(instance, request)) {
          final id = await client.ensureTag(label);
          if (!mergedTagIds.contains(id)) {
            mergedTagIds.add(id);
          }
        }
        if (mergedTagIds.isNotEmpty) {
          updatedPayload['tags'] = mergedTagIds;
        }
        await client.updateSeries(updatedPayload);
        for (final seasonNumber in seasonsToSearch) {
          await client.triggerSeasonSearch(
            seriesId: existingId,
            seasonNumber: seasonNumber,
          );
        }
        return _markSubmitted(
          request,
          instance,
          remoteRequestId: '$existingId',
          progressPercent: 10,
          stage: 'submitted',
        );
      }

      final (rootFolder, profileId) = await _resolveArrDefaults(
        instance,
        request,
        client,
      );
      final tagIds = <int>[];
      for (final label in RequestPayloadParser.mergeTags(instance, request)) {
        final id = await client.ensureTag(label);
        if (!tagIds.contains(id)) {
          tagIds.add(id);
        }
      }
      final added = await client.addSeries(
        tvdbId: tvdbId,
        title: request.title,
        rootFolderPath: rootFolder,
        qualityProfileId: profileId,
        seriesType: request.mediaType == MediaType.anime ? 'anime' : 'standard',
        monitoredSeasons: requestedSeasons,
        monitorMode: monitorMode,
        tags: tagIds,
      );
      return _markSubmitted(
        request,
        instance,
        remoteRequestId: '${added.id}',
        progressPercent: 10,
        stage: 'submitted',
      );
    } finally {
      client.close();
    }
  }

  Future<MediaRequestRecord> _dispatchScryer(
    MediaRequestRecord request,
    ServiceInstanceRecord instance,
  ) async {
    final client = ScryerClient(
      baseUrl: instance.baseUrl,
      apiKey: instance.apiKey ?? '',
      httpClient: httpClient,
      redactor: redactor,
    );
    try {
      final facet = switch (request.mediaType) {
        MediaType.movie => 'movie',
        MediaType.anime => 'anime',
        _ => 'series',
      };
      final rawLibraryId = request.options['libraryId'];
      final instanceLibraryId = instance.extra['defaultScryerLibraryId'];
      final libraryId = rawLibraryId is String && rawLibraryId.trim().isNotEmpty
          ? rawLibraryId.trim()
          : (instanceLibraryId is String && instanceLibraryId.trim().isNotEmpty
                ? instanceLibraryId.trim()
                : null);
      final rawQualityProfileId = request.options['qualityProfileId'];
      final instanceQualityProfileId =
          instance.extra['defaultScryerQualityProfileId'];
      final qualityProfileId = rawQualityProfileId != null
          ? rawQualityProfileId.toString().trim()
          : (instanceQualityProfileId is String &&
                    instanceQualityProfileId.trim().isNotEmpty
                ? instanceQualityProfileId.trim()
                : null);
      final tags = RequestPayloadParser.mergeTags(instance, request);
      final tvdbId = RequestPayloadParser.extractStringExternalId(
        request.options,
        'tvdbId',
      );
      final tmdbId = request.providerId == 'tmdb'
          ? request.externalId
          : RequestPayloadParser.extractStringExternalId(
              request.options,
              'tmdbId',
            );
      final imdbId = RequestPayloadParser.extractStringExternalId(
        request.options,
        'imdbId',
      );
      final anilistId = request.providerId == 'anilist'
          ? request.externalId
          : RequestPayloadParser.extractStringExternalId(
              request.options,
              'anilistId',
            );
      final requestedSeasons = RequestPayloadParser.readRequestedSeasons(
        request.options,
      );
      final rawMonitorType = request.options['monitorType'];
      final monitorType = rawMonitorType is String ? rawMonitorType : null;
      final scryerMonitorType = RequestPayloadParser.mapScryerMonitorType(
        monitorType,
        hasSpecificSeasons: requestedSeasons != null,
      );
      final resolvedQualityProfileId =
          qualityProfileId != null && qualityProfileId.isNotEmpty
          ? qualityProfileId
          : null;
      final existing = await client.findTitleByExternalIds(
        anilistId: anilistId,
        tmdbId: tmdbId,
        tvdbId: tvdbId,
        imdbId: imdbId,
        facet: facet,
      );
      if (existing != null) {
        await client.updateTitleOptions(
          titleId: existing.id,
          qualityProfileId: resolvedQualityProfileId,
          monitorType: scryerMonitorType,
          seasonNumbers: requestedSeasons,
        );
        if (tags.isNotEmpty) {
          await client.addTagsToTitle(titleId: existing.id, tags: tags);
        }
        if (scryerMonitorType == 'ADVANCED' &&
            requestedSeasons != null &&
            requestedSeasons.isNotEmpty) {
          for (final seasonNumber in requestedSeasons) {
            await client.triggerAcquisitionSearch(
              titleId: existing.id,
              seasonNumber: seasonNumber,
            );
          }
        } else {
          await client.triggerAcquisitionSearch(titleId: existing.id);
        }
        return _markSubmitted(
          request,
          instance,
          remoteRequestId: normalizeOptionalText(existing.id),
          progressPercent: 15,
          stage: 'queued',
        );
      }
      final rawRootFolder = request.options['rootFolderPath'];
      final rootFolderPath =
          rawRootFolder is String && rawRootFolder.trim().isNotEmpty
          ? rawRootFolder.trim()
          : instance.defaultRootFolder;
      final result = await client.addTitleAndQueueDownload(
        name: request.title,
        facet: facet,
        tvdbId: tvdbId,
        tmdbId: tmdbId,
        imdbId: imdbId,
        anilistId: anilistId,
        rootFolderPath: rootFolderPath,
        libraryId: libraryId,
        qualityProfileId: resolvedQualityProfileId,
        monitorType: scryerMonitorType,
        seasonNumbers: requestedSeasons,
        tags: tags,
      );
      return _markSubmitted(
        request,
        instance,
        remoteRequestId: normalizeOptionalText(result.titleId),
        progressPercent: 15,
        stage: 'queued',
      );
    } finally {
      client.close();
    }
  }

  Future<MediaRequestRecord> _dispatchFulfillment(
    MediaRequestRecord request,
    ServiceInstanceRecord instance, {
    required String requesterUsername,
  }) async {
    final client = integrationService.createFulfillmentClient(instance);
    try {
      // Fulfillment services can send signed callbacks before POST returns.
      database.requests.transitionIfAccepted(
        request.id,
        predicate: (current) =>
            current.status != RequestStatus.cancelled &&
            current.status != RequestStatus.denied &&
            current.status != RequestStatus.failed &&
            current.status != RequestStatus.available,
        fulfillmentInstanceId: instance.id,
        now: clock(),
      );
      final outboundOptions = <String, Object?>{
        for (final key in RequestPayloadParser.fulfillmentOptionAllowlist)
          if (request.options[key] != null) key: request.options[key],
      };
      final rawSourceUrl = request.options['sourceUrl'];
      final sourceUrl = rawSourceUrl is String && rawSourceUrl.isNotEmpty
          ? rawSourceUrl
          : null;
      final job = await client.createRequest(
        FulfillmentRequestPayload(
          externalId: request.externalId,
          providerId: request.providerId,
          sourceUrl: sourceUrl,
          title: request.title,
          isAdult: request.isAdult,
          translate: request.options['translate'] == true,
          requestedBy: requesterUsername,
          requestedByUserId: request.requestedByUserId,
          uniseerrRequestId: request.id,
          options: outboundOptions,
        ),
      );
      final nextStatus = RequestReconciler.parseFulfillmentStatus(job.status);
      final normalizedMessage = normalizeOptionalText(job.message);
      final normalizedError = normalizeOptionalText(job.error);
      return database.requests.transitionIfAccepted(
            request.id,
            predicate: (current) =>
                RequestReconciler.acceptsFulfillmentUpdate(
                  current,
                  nextStatus,
                  job.progressPercent,
                ) &&
                (current.remoteRequestId == null ||
                    current.remoteRequestId == job.remoteRequestId),
            status: nextStatus,
            fulfillmentInstanceId: instance.id,
            remoteRequestId: normalizeOptionalText(job.remoteRequestId),
            progressPercent: job.progressPercent,
            stage: normalizeOptionalText(job.stage),
            message: normalizedMessage,
            clearMessage: normalizedMessage == null,
            error: normalizedError,
            clearError: normalizedError == null,
            now: clock(),
          ) ??
          database.requests.getMediaRequestById(request.id) ??
          request;
    } finally {
      client.close();
    }
  }

  Future<(String, int)> _resolveArrDefaults(
    ServiceInstanceRecord instance,
    MediaRequestRecord request,
    ArrV3Client client,
  ) async {
    final rawRootFolder = request.options['rootFolderPath'];
    final overrideRootFolder =
        rawRootFolder is String && rawRootFolder.trim().isNotEmpty
        ? rawRootFolder.trim()
        : null;
    final rootFolder =
        overrideRootFolder ??
        instance.defaultRootFolder ??
        (await client.getRootFolders()).firstOrNull?.path;

    int? overrideProfileId;
    final rawProfileId = request.options['qualityProfileId'];
    if (rawProfileId is int) {
      overrideProfileId = rawProfileId;
    } else if (rawProfileId is String && rawProfileId.trim().isNotEmpty) {
      overrideProfileId = int.tryParse(rawProfileId.trim());
      if (overrideProfileId == null) {
        throw ValidationError(
          '${instance.name} requires a numeric qualityProfileId.',
        );
      }
    }
    final profileId =
        overrideProfileId ??
        instance.defaultQualityProfileId ??
        (await client.getQualityProfiles()).firstOrNull?.id;
    if (rootFolder == null || profileId == null) {
      throw UpstreamError(
        '${instance.name} has no root folder or quality profile configured.',
      );
    }
    return (rootFolder, profileId);
  }

  MediaRequestRecord _markSubmitted(
    MediaRequestRecord request,
    ServiceInstanceRecord instance, {
    required String? remoteRequestId,
    required double progressPercent,
    required String stage,
  }) {
    return database.requests.transitionIfAccepted(
          request.id,
          predicate: (current) => RequestReconciler.acceptsFulfillmentUpdate(
            current,
            RequestStatus.submitted,
            progressPercent,
          ),
          status: RequestStatus.submitted,
          fulfillmentInstanceId: instance.id,
          remoteRequestId: remoteRequestId,
          progressPercent: progressPercent,
          stage: stage,
          message: 'Queued in ${instance.name}.',
          clearError: true,
          now: clock(),
        ) ??
        database.requests.getMediaRequestById(request.id) ??
        request;
  }
}
