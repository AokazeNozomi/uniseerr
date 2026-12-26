import 'package:uniseerr_core/arr_server.dart';

import '../config/inkarr_config.dart';
import '../services/fulfillment_service.dart';

/// Registers health probe, Fulfillment system status, redacted configuration
/// summary, and authenticated zero-CDN Swagger UI routes for Inkarr.
void registerSystemDocsRoutes({
  required RouteRegistry registry,
  required InkarrConfig config,
  required FulfillmentService fulfillmentService,
  String? openApiYamlOverride,
  String? openApiSpecPath,
}) => registerArrSystemDocsRoutes(
  appName: 'Inkarr',
  registry: registry,
  systemStatusProvider: () async =>
      (await fulfillmentService.getSystemStatus()).toJson(),
  summaryProvider: config.toRedactedSummary,
  staticDirectory: config.staticDir,
  openApiYamlOverride: openApiYamlOverride,
  openApiSpecPath: openApiSpecPath,
);
