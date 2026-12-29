import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:uniseerr_core/uniseerr_core.dart';

import '../clients/jellyfin_client.dart';
import '../clients/komga_client.dart';
import '../clients/radarr_client.dart';
import '../clients/scryer_client.dart';
import '../clients/shoko_client.dart';
import '../clients/sonarr_client.dart';
import '../domain/media_identity.dart';
import '../storage/uniseerr_database.dart';
import '../storage/uniseerr_models.dart';
import 'portal_serializers.dart';

/// Manages CRUD, secret redaction, connection testing, and capability summaries
/// for external `*arr`, fulfillment, and media server integrations.
class IntegrationService {
  IntegrationService({
    required this.database,
    SecretRedactor? redactor,
    this.httpClient,
    DateTime Function()? clock,
  }) : redactor = redactor ?? SecretRedactor(),
       _clock = clock ?? DateTime.now {
    registerAllInstanceSecrets();
  }

  static final Random _random = Random.secure();

  final UniseerrDatabase database;
  final SecretRedactor redactor;
  final http.Client? httpClient;
  final DateTime Function() _clock;

  /// Registers every stored instance API key and webhook secret with
  /// [redactor] so secrets never leak in logs or error responses.
  void registerAllInstanceSecrets() {
    for (final instance in database.listInstances()) {
      redactor
        ..register(instance.apiKey)
        ..register(instance.webhookSecret);
    }
  }

  /// Lists all configured service instances (redacted).
  List<Map<String, Object?>> listInstances({
    ServiceInstanceKind? kind,
    bool? enabled,
  }) => database
      .listInstances(kind: kind, enabled: enabled)
      .map(PortalSerializers.serviceInstance)
      .toList(growable: false);

  /// Creates a new service instance and registers its secrets with [redactor].
  ServiceInstanceRecord createInstance(Map<String, Object?> payload) {
    final kind = PortalSerializers.parseServiceInstanceKind(
      PortalSerializers.requireString(payload, 'kind'),
    );
    final name = PortalSerializers.requireString(payload, 'name');
    final baseUrl = PortalSerializers.requireString(payload, 'baseUrl');
    PortalSerializers.parseBaseUri(baseUrl);
    final publicUrl = _optionalNonBlankString(payload, 'publicUrl');
    if (publicUrl != null) {
      PortalSerializers.parseBaseUri(publicUrl);
    }
    final apiKey = _optionalNonBlankString(payload, 'apiKey');
    final webhookSecret = _optionalNonBlankString(payload, 'webhookSecret');
    final requestedId = PortalSerializers.optionalString(payload, 'id');
    final id = requestedId != null
        ? _validateInstanceId(requestedId)
        : _generateInstanceId(kind);
    final isAdult =
        _optionalBool(payload, 'isAdult') ??
        kind == ServiceInstanceKind.whisparr;
    final enabled = _optionalBool(payload, 'enabled') ?? true;
    final isDefault = _optionalBool(payload, 'isDefault') ?? false;
    final is4k = _optionalBool(payload, 'is4k') ?? false;
    final mediaTypes = _parseMediaTypes(payload['mediaTypes'], kind);
    final defaultRootFolder = _optionalNonBlankString(
      payload,
      'defaultRootFolder',
    );
    final defaultQualityProfileId = _optionalInt(
      payload,
      'defaultQualityProfileId',
    );
    final defaultScryerQualityProfileId = _optionalNonBlankString(
      payload,
      'defaultScryerQualityProfileId',
    );
    final defaultScryerLibraryId = _optionalNonBlankString(
      payload,
      'defaultScryerLibraryId',
    );
    final defaultTags = _parseTagsList(payload, 'defaultTags');
    final extra = <String, Object?>{
      'isDefault': isDefault,
      'is4k': is4k,
      'defaultScryerQualityProfileId': ?defaultScryerQualityProfileId,
      'defaultScryerLibraryId': ?defaultScryerLibraryId,
      if (defaultTags.isNotEmpty) 'defaultTags': defaultTags,
    };

    final created = database.createInstance(
      id: id,
      kind: kind,
      name: name,
      baseUrl: baseUrl,
      publicUrl: publicUrl,
      apiKey: apiKey,
      webhookSecret: webhookSecret,
      mediaTypes: mediaTypes,
      isAdult: isAdult,
      enabled: enabled,
      defaultRootFolder: defaultRootFolder,
      defaultQualityProfileId: defaultQualityProfileId,
      extra: extra,
      now: _clock(),
    );
    redactor
      ..register(created.apiKey)
      ..register(created.webhookSecret);
    return created;
  }

  /// Updates an existing service instance while enforcing the database
  /// origin-change secret guard.
  ServiceInstanceRecord updateInstance(
    String instanceId,
    Map<String, Object?> payload,
  ) {
    final existing = database.getInstanceById(instanceId);
    if (existing == null) {
      throw NotFoundError('Service instance "$instanceId" was not found.');
    }
    final baseUrl = payload.containsKey('baseUrl')
        ? PortalSerializers.requireString(payload, 'baseUrl')
        : null;
    if (baseUrl != null) {
      PortalSerializers.parseBaseUri(baseUrl);
    }
    final clearPublicUrl = _optionalBool(payload, 'clearPublicUrl') ?? false;
    if (clearPublicUrl) {
      _validateClearConflict(payload, 'publicUrl', 'clearPublicUrl');
    }
    final publicUrl = clearPublicUrl
        ? null
        : _optionalNonBlankString(payload, 'publicUrl');
    if (publicUrl != null) {
      PortalSerializers.parseBaseUri(publicUrl);
    }
    final clearApiKey = _optionalBool(payload, 'clearApiKey') ?? false;
    if (clearApiKey) {
      _validateClearConflict(payload, 'apiKey', 'clearApiKey');
    }
    final apiKey = clearApiKey
        ? null
        : _optionalNonBlankString(payload, 'apiKey');
    final clearWebhookSecret =
        _optionalBool(payload, 'clearWebhookSecret') ?? false;
    if (clearWebhookSecret) {
      _validateClearConflict(payload, 'webhookSecret', 'clearWebhookSecret');
    }
    final webhookSecret = clearWebhookSecret
        ? null
        : _optionalNonBlankString(payload, 'webhookSecret');
    final clearDefaultRootFolder =
        _optionalBool(payload, 'clearDefaultRootFolder') ?? false;
    if (clearDefaultRootFolder) {
      _validateClearConflict(
        payload,
        'defaultRootFolder',
        'clearDefaultRootFolder',
      );
    }
    final defaultRootFolder = clearDefaultRootFolder
        ? null
        : _optionalNonBlankString(payload, 'defaultRootFolder');
    final clearDefaultQualityProfileId =
        _optionalBool(payload, 'clearDefaultQualityProfileId') ?? false;

    final nextExtra = Map<String, Object?>.from(existing.extra);
    final isDefault = _optionalBool(payload, 'isDefault');
    if (isDefault != null) {
      nextExtra['isDefault'] = isDefault;
    }
    final is4k = _optionalBool(payload, 'is4k');
    if (is4k != null) {
      nextExtra['is4k'] = is4k;
    }
    final clearDefaultScryerQualityProfileId =
        _optionalBool(payload, 'clearDefaultScryerQualityProfileId') ?? false;
    if (clearDefaultScryerQualityProfileId) {
      _validateClearConflict(
        payload,
        'defaultScryerQualityProfileId',
        'clearDefaultScryerQualityProfileId',
      );
      nextExtra.remove('defaultScryerQualityProfileId');
    } else if (payload.containsKey('defaultScryerQualityProfileId')) {
      final value = _optionalNonBlankString(
        payload,
        'defaultScryerQualityProfileId',
      );
      if (value == null) {
        nextExtra.remove('defaultScryerQualityProfileId');
      } else {
        nextExtra['defaultScryerQualityProfileId'] = value;
      }
    }
    final clearDefaultScryerLibraryId =
        _optionalBool(payload, 'clearDefaultScryerLibraryId') ?? false;
    if (clearDefaultScryerLibraryId) {
      _validateClearConflict(
        payload,
        'defaultScryerLibraryId',
        'clearDefaultScryerLibraryId',
      );
      nextExtra.remove('defaultScryerLibraryId');
    } else if (payload.containsKey('defaultScryerLibraryId')) {
      final value = _optionalNonBlankString(payload, 'defaultScryerLibraryId');
      if (value == null) {
        nextExtra.remove('defaultScryerLibraryId');
      } else {
        nextExtra['defaultScryerLibraryId'] = value;
      }
    }
    if (payload.containsKey('defaultTags')) {
      final tags = _parseTagsList(payload, 'defaultTags');
      if (tags.isEmpty) {
        nextExtra.remove('defaultTags');
      } else {
        nextExtra['defaultTags'] = tags;
      }
    }

    final updated = database.updateInstance(
      instanceId,
      name: payload.containsKey('name')
          ? PortalSerializers.requireString(payload, 'name')
          : null,
      baseUrl: baseUrl,
      publicUrl: publicUrl,
      clearPublicUrl: clearPublicUrl,
      apiKey: apiKey,
      clearApiKey: clearApiKey,
      webhookSecret: webhookSecret,
      clearWebhookSecret: clearWebhookSecret,
      mediaTypes: payload.containsKey('mediaTypes')
          ? _parseMediaTypes(payload['mediaTypes'], existing.kind)
          : null,
      isAdult: _optionalBool(payload, 'isAdult'),
      enabled: _optionalBool(payload, 'enabled'),
      defaultRootFolder: defaultRootFolder,
      clearDefaultRootFolder: clearDefaultRootFolder,
      defaultQualityProfileId: clearDefaultQualityProfileId
          ? null
          : _optionalInt(payload, 'defaultQualityProfileId'),
      clearDefaultQualityProfileId: clearDefaultQualityProfileId,
      extra: nextExtra,
      now: _clock(),
    );
    if (!existing.isAdult && updated.isAdult) {
      database.ratchetInstanceAdultData(instanceId, now: _clock());
    }
    redactor
      ..register(updated.apiKey)
      ..register(updated.webhookSecret);
    return updated;
  }

  /// Deletes a service instance by [instanceId].
  void deleteInstance(String instanceId) {
    final deleted = database.deleteInstance(instanceId);
    if (!deleted) {
      throw NotFoundError('Service instance "$instanceId" was not found.');
    }
  }

  /// Tests live connectivity against the configured instance's real status or
  /// health endpoint and records the redacted outcome.
  Future<Map<String, Object?>> testConnection(String instanceId) async {
    final instance = database.getInstanceById(instanceId);
    if (instance == null) {
      throw NotFoundError('Service instance "$instanceId" was not found.');
    }
    final apiKey = instance.apiKey ?? '';
    final stopwatch = Stopwatch()..start();
    var ok = false;
    var message = '';
    String? version;

    try {
      switch (instance.kind) {
        case ServiceInstanceKind.radarr:
          final client = RadarrClient(
            baseUrl: instance.baseUrl,
            apiKey: apiKey,
            httpClient: httpClient,
            redactor: redactor,
          );
          try {
            final status = await client.getSystemStatus();
            ok = true;
            version = status.version;
            message = 'Connected to ${status.appName} v${status.version}.';
          } finally {
            client.close();
          }
        case ServiceInstanceKind.sonarr:
        case ServiceInstanceKind.whisparr:
          final serviceLabel = instance.kind == ServiceInstanceKind.whisparr
              ? 'Whisparr'
              : 'Sonarr';
          final client = SonarrClient(
            baseUrl: instance.baseUrl,
            apiKey: apiKey,
            serviceName: serviceLabel,
            httpClient: httpClient,
            redactor: redactor,
          );
          try {
            final status = await client.getSystemStatus();
            ok = true;
            version = status.version;
            message = 'Connected to $serviceLabel v${status.version}.';
          } finally {
            client.close();
          }
        case ServiceInstanceKind.scryer:
          final client = ScryerClient(
            baseUrl: instance.baseUrl,
            apiKey: apiKey,
            httpClient: httpClient,
            redactor: redactor,
          );
          try {
            await client.getHealth();
            ok = true;
            message = 'Scryer health check passed. API key not verified.';
          } finally {
            client.close();
          }
        case ServiceInstanceKind.inkarr:
        case ServiceInstanceKind.phonarr:
          final client = FulfillmentClient(
            baseUrl: instance.baseUrl,
            apiKey: apiKey,
            httpClient: httpClient,
            redactor: redactor,
          );
          try {
            final status = await client.getSystemStatus();
            ok = true;
            version = status.version;
            message = 'Connected to ${status.appName} v${status.version}.';
          } finally {
            client.close();
          }
        case ServiceInstanceKind.jellyfin:
          final client = JellyfinClient(
            baseUrl: instance.baseUrl,
            apiKey: apiKey,
            publicUrl: instance.publicUrl,
            httpClient: httpClient,
            redactor: redactor,
          );
          try {
            final info = await client.getSystemInfo();
            ok = true;
            version = info['Version'] as String?;
            final serverName = (info['ServerName'] as String?) ?? 'Jellyfin';
            message = version != null
                ? 'Connected to $serverName v$version.'
                : 'Connected to $serverName.';
          } finally {
            client.close();
          }
        case ServiceInstanceKind.komga:
          final client = KomgaClient(
            baseUrl: instance.baseUrl,
            apiKey: apiKey,
            publicUrl: instance.publicUrl,
            httpClient: httpClient,
            redactor: redactor,
          );
          try {
            await client.getUserMe();
            ok = true;
            message = 'Connected to Komga.';
          } finally {
            client.close();
          }
        case ServiceInstanceKind.shoko:
          final client = ShokoClient(
            baseUrl: instance.baseUrl,
            apiKey: apiKey,
            publicUrl: instance.publicUrl,
            httpClient: httpClient,
            redactor: redactor,
          );
          try {
            await client.getCurrentUser();
            ok = true;
            message = 'Connected to Shoko.';
          } finally {
            client.close();
          }
      }
    } on DomainError catch (error) {
      ok = false;
      message = redactor.redactString(error.message);
    } on Object catch (error) {
      ok = false;
      message = redactor.redactString('Connection failed: $error');
    } finally {
      stopwatch.stop();
    }

    final safeMessage = redactor.redactString(message);
    final latest = database.getInstanceById(instanceId);
    if (latest != null) {
      final updatedExtra = Map<String, Object?>.from(latest.extra)
        ..['lastTestStatus'] = ok ? 'ok' : 'error'
        ..['lastTestMessage'] = safeMessage
        ..['lastTestedAt'] = _clock().toUtc().toIso8601String();
      database.updateInstance(instanceId, extra: updatedExtra, now: _clock());
    }

    return <String, Object?>{
      'ok': ok,
      'message': safeMessage,
      'latencyMs': stopwatch.elapsedMilliseconds,
      'version': ?version,
    };
  }

  /// Fetches live root folders, quality profiles, tags (and Scryer libraries)
  /// from an `*arr` v3 or Scryer instance.
  Future<Map<String, Object?>> getInstanceOptions(String instanceId) async {
    final instance = database.getInstanceById(instanceId);
    if (instance == null) {
      throw NotFoundError('Service instance "$instanceId" was not found.');
    }
    final apiKey = instance.apiKey ?? '';
    switch (instance.kind) {
      case ServiceInstanceKind.radarr:
        final client = RadarrClient(
          baseUrl: instance.baseUrl,
          apiKey: apiKey,
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          final rootFolders = await client.getRootFolders();
          final qualityProfiles = await client.getQualityProfiles();
          final tags = await client.getTags();
          return <String, Object?>{
            'rootFolders': rootFolders
                .map((entry) => entry.toJson())
                .toList(growable: false),
            'qualityProfiles': qualityProfiles
                .map((entry) => entry.toJson())
                .toList(growable: false),
            'tags': tags.map((entry) => entry.toJson()).toList(growable: false),
          };
        } finally {
          client.close();
        }
      case ServiceInstanceKind.sonarr:
      case ServiceInstanceKind.whisparr:
        final serviceLabel = instance.kind == ServiceInstanceKind.whisparr
            ? 'Whisparr'
            : 'Sonarr';
        final client = SonarrClient(
          baseUrl: instance.baseUrl,
          apiKey: apiKey,
          serviceName: serviceLabel,
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          final rootFolders = await client.getRootFolders();
          final qualityProfiles = await client.getQualityProfiles();
          final tags = await client.getTags();
          return <String, Object?>{
            'rootFolders': rootFolders
                .map((entry) => entry.toJson())
                .toList(growable: false),
            'qualityProfiles': qualityProfiles
                .map((entry) => entry.toJson())
                .toList(growable: false),
            'tags': tags.map((entry) => entry.toJson()).toList(growable: false),
          };
        } finally {
          client.close();
        }
      case ServiceInstanceKind.scryer:
        final facet = instance.mediaTypes.contains(MediaType.anime)
            ? 'anime'
            : instance.mediaTypes.contains(MediaType.movie)
            ? 'movie'
            : 'series';
        final client = ScryerClient(
          baseUrl: instance.baseUrl,
          apiKey: apiKey,
          httpClient: httpClient,
          redactor: redactor,
        );
        try {
          final rootFolders = await client.getRootFolders(facet);
          final qualityProfiles = await client.getQualityProfiles(facet: facet);
          final tags = await client.getTagDefinitions();
          final libraries = await client.getLibraries(facet: facet);
          return <String, Object?>{
            'facet': facet,
            'rootFolders': rootFolders
                .map((entry) => entry.toJson())
                .toList(growable: false),
            'qualityProfiles': qualityProfiles
                .map((entry) => entry.toJson())
                .toList(growable: false),
            'tags': tags.map((entry) => entry.toJson()).toList(growable: false),
            'libraries': libraries
                .map((entry) => entry.toJson())
                .toList(growable: false),
          };
        } finally {
          client.close();
        }
      case ServiceInstanceKind.inkarr:
      case ServiceInstanceKind.phonarr:
      case ServiceInstanceKind.jellyfin:
      case ServiceInstanceKind.komga:
      case ServiceInstanceKind.shoko:
        throw ValidationError(
          'Service kind "${instance.kind.wireValue}" does not support fetchable options.',
        );
    }
  }

  /// Selects the best enabled instance matching [kind] (preferring
  /// `isDefault`, matching adult flag when specified, and strictly isolating
  /// 4K instances from non-4K requests).
  ServiceInstanceRecord? selectPreferredInstance(
    ServiceInstanceKind kind, {
    bool? isAdult,
    bool is4k = false,
    MediaType? mediaType,
  }) {
    final candidates = database
        .listInstances(kind: kind, enabled: true)
        .where(
          (entry) =>
              mediaType == null ||
              entry.mediaTypes.isEmpty ||
              entry.mediaTypes.contains(mediaType),
        )
        .toList(growable: false);
    if (candidates.isEmpty) {
      return null;
    }
    final tierCandidates = is4k
        ? candidates.where((entry) => entry.extra['is4k'] == true).toList()
        : candidates.where((entry) => entry.extra['is4k'] != true).toList();
    if (tierCandidates.isEmpty) {
      return null;
    }
    final filtered = isAdult == null
        ? tierCandidates
        : tierCandidates.where((entry) => entry.isAdult == isAdult).toList();
    final pool = filtered.isNotEmpty
        ? filtered
        : (isAdult == true
              ? tierCandidates
              : tierCandidates.where((entry) => !entry.isAdult).toList());
    if (pool.isEmpty) {
      return null;
    }
    for (final entry in pool) {
      if (entry.extra['isDefault'] == true) {
        return entry;
      }
    }
    return pool.first;
  }

  /// Creates a [FulfillmentClient] for an enabled `inkarr`/`phonarr` instance.
  FulfillmentClient createFulfillmentClient(ServiceInstanceRecord instance) {
    return FulfillmentClient(
      baseUrl: instance.baseUrl,
      apiKey: instance.apiKey ?? '',
      httpClient: httpClient,
      redactor: redactor,
    );
  }

  static List<MediaType> _parseMediaTypes(
    Object? raw,
    ServiceInstanceKind kind,
  ) {
    if (raw != null) {
      if (raw is! List) {
        throw const ValidationError(
          'Field "mediaTypes" must be an array of media domain strings.',
        );
      }
      final parsed = <MediaType>[];
      for (final entry in raw) {
        if (entry is! String) {
          throw const ValidationError(
            'Field "mediaTypes" entries must be strings.',
          );
        }
        parsed.add(PortalSerializers.parseMediaType(entry));
      }
      if (parsed.isNotEmpty) {
        return parsed;
      }
    }
    return switch (kind) {
      ServiceInstanceKind.radarr => const <MediaType>[MediaType.movie],
      ServiceInstanceKind.sonarr => const <MediaType>[
        MediaType.tv,
        MediaType.anime,
      ],
      ServiceInstanceKind.whisparr => const <MediaType>[MediaType.tv],
      ServiceInstanceKind.scryer => const <MediaType>[
        MediaType.tv,
        MediaType.anime,
      ],
      ServiceInstanceKind.inkarr => const <MediaType>[MediaType.manga],
      ServiceInstanceKind.phonarr => const <MediaType>[MediaType.audio],
      ServiceInstanceKind.jellyfin => const <MediaType>[
        MediaType.movie,
        MediaType.tv,
        MediaType.anime,
      ],
      ServiceInstanceKind.komga => const <MediaType>[MediaType.manga],
      ServiceInstanceKind.shoko => const <MediaType>[MediaType.anime],
    };
  }

  static String _validateInstanceId(String rawId) {
    final normalized = rawId.trim().toLowerCase();
    final valid = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(normalized);
    if (!valid) {
      throw const ValidationError(
        'Instance ID must contain only lowercase letters, digits, hyphens, or underscores.',
      );
    }
    return normalized;
  }

  static String _generateInstanceId(ServiceInstanceKind kind) {
    final hex = List<String>.generate(
      6,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return '${kind.wireValue}-$hex';
  }

  static int? _optionalInt(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is int) {
      return value;
    }
    throw ValidationError('Field "$key" must be an integer.');
  }

  static bool? _optionalBool(Map<String, Object?> json, String key) {
    if (!json.containsKey(key)) {
      return null;
    }
    final value = json[key];
    if (value is bool) {
      return value;
    }
    throw ValidationError('Field "$key" must be a boolean.');
  }

  static void _validateClearConflict(
    Map<String, Object?> payload,
    String key,
    String clearKey,
  ) {
    if (!payload.containsKey(key) || payload[key] == null) {
      return;
    }
    final value = payload[key];
    if (value is! String || value.trim().isNotEmpty) {
      throw ValidationError(
        'Cannot simultaneously supply "$key" and "$clearKey".',
      );
    }
  }

  static String? _optionalNonBlankString(
    Map<String, Object?> json,
    String key,
  ) {
    if (!json.containsKey(key)) {
      return null;
    }
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is! String || value.trim().isEmpty) {
      throw ValidationError('Field "$key" must be a non-empty string.');
    }
    return value.trim();
  }

  static List<String> _parseTagsList(Map<String, Object?> json, String key) {
    if (!json.containsKey(key) || json[key] == null) {
      return const <String>[];
    }
    final raw = json[key];
    if (raw is! List) {
      throw ValidationError('Field "$key" must be an array of strings.');
    }
    final result = <String>[];
    final seenLower = <String>{};
    for (final entry in raw) {
      if (entry is! String) {
        throw ValidationError('Field "$key" entries must be strings.');
      }
      final trimmed = entry.trim();
      if (trimmed.isEmpty) {
        continue;
      }
      if (seenLower.add(trimmed.toLowerCase())) {
        result.add(trimmed);
      }
    }
    return result;
  }
}
