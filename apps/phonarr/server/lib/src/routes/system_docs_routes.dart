import 'package:uniseerr_core/arr_server.dart';

import '../config/phonarr_config.dart';
import '../services/fulfillment_service.dart';

/// Registers health check, Fulfillment system status, redacted summary, and
/// authenticated zero-CDN Swagger UI routes for Phonarr.
void registerSystemDocsRoutes({
  required RouteRegistry registry,
  required PhonarrConfig config,
  required FulfillmentService fulfillmentService,
  String? openApiYamlOverride,
  String? openApiSpecPath,
}) => registerArrSystemDocsRoutes(
  appName: 'Phonarr',
  registry: registry,
  systemStatusProvider: () async =>
      (await fulfillmentService.getSystemStatus()).toJson(),
  summaryProvider: config.toRedactedSummary,
  staticDirectory: config.staticDir,
  openApiYamlOverride: openApiYamlOverride,
  openApiSpecPath: openApiSpecPath,
);
