/// Shared receiver server boilerplate for Inkarr and Phonarr.
///
/// This entrypoint is intentionally separate from `uniseerr_core.dart` and
/// must NEVER be imported by the pure-API `apps/uniseerr` portal.
library;

export 'src/arr_server/archive_extraction_session.dart';
export 'src/arr_server/arr_core_schema.dart';
export 'src/arr_server/arr_download_poller.dart';
export 'src/arr_server/arr_records.dart';
export 'src/arr_server/arr_runner_rpc_transport.dart';
export 'src/arr_server/auth_config.dart';
export 'src/arr_server/auth_repository.dart';
export 'src/arr_server/auth_routes.dart';
export 'src/arr_server/auth_service.dart';
export 'src/arr_server/cover_cache_service.dart';
export 'src/arr_server/fulfillment_request_repository.dart';
export 'src/arr_server/http_json.dart';
export 'src/arr_server/job_queue_repository.dart';
export 'src/arr_server/route_registry.dart';
export 'src/arr_server/setting_redaction.dart';
export 'src/arr_server/settings_repository.dart';
export 'src/arr_server/system_docs_routes.dart';
export 'src/arr_server/webhook_dispatcher.dart';
export 'src/files/archive_extractor.dart';
export 'src/files/archive_preflight.dart';
export 'src/files/zip_preflight.dart';
export 'src/fulfillment/runner_rpc_models.dart';
export 'src/indexers/prowlarr_client.dart';
export 'src/indexers/qbittorrent_client.dart';
export 'src/indexers/remote_path_mapper.dart';
export 'src/indexers/sabnzbd_client.dart';
