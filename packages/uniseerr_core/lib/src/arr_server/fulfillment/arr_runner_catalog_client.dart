import 'package:meta/meta.dart';

import '../../errors/domain_errors.dart';
import '../../fulfillment/fulfillment_models.dart';
import '../../fulfillment/json_readers.dart';
import '../../security/setting_redaction.dart';
import 'arr_runner_rpc_transport.dart';

/// Paginated catalog response returned by runner `browse` and `search` RPC
/// operations.
@immutable
final class RunnerCatalogPage {
  const RunnerCatalogPage({
    required this.items,
    this.hasMore = false,
    this.nextCursor,
    this.warnings = const <String>[],
  });

  final List<FulfillmentCatalogItem> items;
  final bool hasMore;
  final String? nextCursor;
  final List<String> warnings;

  Map<String, Object?> toJson() => <String, Object?>{
    'items': items.map((item) => item.toJson()).toList(growable: false),
    'hasMore': hasMore,
    if (nextCursor != null) 'nextCursor': nextCursor,
    if (warnings.isNotEmpty) 'warnings': warnings,
  };
}

/// Shared catalog browse/search RPC wrapper over [ArrRunnerRpcTransport].
///
/// Registers secret-like per-extension setting values ephemerally with the
/// transport's [SecretRedactor] before issuing runner requests.
final class ArrRunnerCatalogClient {
  const ArrRunnerCatalogClient(this.transport);

  final ArrRunnerRpcTransport transport;

  /// Registers eligible secret-like values in [settings] as ephemeral secrets
  /// on [transport]'s redactor so they cannot leak in logs or error messages.
  void registerSecretSettings(Map<String, Object?> settings) {
    for (final secretValue in collectSecretSettingValues(settings)) {
      transport.redactor.registerEphemeral(secretValue);
    }
  }

  /// Calls the runner's `browse` operation for a staged extension.
  Future<RunnerCatalogPage> browse({
    required String stagedId,
    String? mode,
    String? sort,
    String? query,
    String? cursor,
    int page = 1,
    int? limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    registerSecretSettings(settings);
    final json = await transport.postJson(
      const <String>['rpc', 'v1', 'sessions', 'browse'],
      <String, Object?>{
        'stagedId': stagedId,
        if (mode != null && mode.isNotEmpty) 'mode': mode,
        if (sort != null && sort.isNotEmpty) 'sort': sort,
        if (query != null && query.isNotEmpty) 'query': query,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
        'page': page,
        'limit': ?limit,
        'settings': settings,
      },
    );
    return decodeCatalogPage(json);
  }

  /// Calls the runner's `search` operation for a staged extension.
  Future<RunnerCatalogPage> search({
    required String stagedId,
    required String query,
    String? cursor,
    int page = 1,
    int? limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    registerSecretSettings(settings);
    final json = await transport.postJson(
      const <String>['rpc', 'v1', 'sessions', 'search'],
      <String, Object?>{
        'stagedId': stagedId,
        'query': query,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
        'page': page,
        'limit': ?limit,
        'settings': settings,
      },
    );
    return decodeCatalogPage(json);
  }

  /// Decodes a runner catalog page response payload into a [RunnerCatalogPage].
  RunnerCatalogPage decodeCatalogPage(Map<String, Object?> json) {
    final rawItems = json['items'];
    if (rawItems is! List) {
      throw UpstreamError(
        'Expected "items" array in ${transport.serviceName} catalog response.',
      );
    }
    final items = <FulfillmentCatalogItem>[];
    for (final rawItem in rawItems) {
      if (rawItem is! Map) {
        continue;
      }
      try {
        items.add(FulfillmentCatalogItem.fromJson(stringKeyMap(rawItem)));
      } on FormatException catch (error) {
        throw UpstreamError(
          'Malformed catalog item from ${transport.serviceName}: ${error.message}',
        );
      }
    }
    final rawNextCursor = json['nextCursor'];
    final nextCursor = rawNextCursor is String && rawNextCursor.isNotEmpty
        ? rawNextCursor
        : null;
    final rawWarnings = json['warnings'];
    final warnings = rawWarnings is List
        ? List<String>.unmodifiable(
            rawWarnings
                .whereType<String>()
                .where((warning) => warning.trim().isNotEmpty)
                .map(transport.redactor.redactString),
          )
        : const <String>[];
    return RunnerCatalogPage(
      items: List<FulfillmentCatalogItem>.unmodifiable(items),
      hasMore: json['hasMore'] == true,
      nextCursor: nextCursor,
      warnings: warnings,
    );
  }
}
