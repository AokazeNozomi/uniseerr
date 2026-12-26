/// Shared receiver server boilerplate for Inkarr and Phonarr.
///
/// This entrypoint is intentionally separate from `uniseerr_core.dart` and
/// must NEVER be imported by the pure-API `apps/uniseerr` portal.
library;

export 'src/arr_server/auth_config.dart';
export 'src/arr_server/auth_repository.dart';
export 'src/arr_server/auth_routes.dart';
export 'src/arr_server/auth_service.dart';
export 'src/arr_server/concurrency_gate.dart';
export 'src/arr_server/http_json.dart';
export 'src/arr_server/image_magic.dart';
export 'src/arr_server/internal_http_client.dart';
export 'src/arr_server/route_registry.dart';
export 'src/arr_server/webhook_dispatcher.dart';
