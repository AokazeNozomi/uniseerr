/// Shared receiver server boilerplate for Inkarr and Phonarr.
///
/// This entrypoint is intentionally separate from `uniseerr_core.dart` and
/// must NEVER be imported by the pure-API `apps/uniseerr` portal.
library;

export 'src/arr_server/auth/auth_config.dart';
export 'src/arr_server/auth/auth_repository.dart';
export 'src/arr_server/auth/auth_routes.dart';
export 'src/arr_server/auth/auth_service.dart';
export 'src/arr_server/extensions/arr_extension_lifecycle.dart';
export 'src/arr_server/extensions/cover_cache_service.dart';
export 'src/arr_server/extensions/extension_settings_routes.dart';
export 'src/arr_server/extensions/fulfillment_routes.dart';
export 'src/arr_server/extensions/system_docs_routes.dart';
export 'src/arr_server/fulfillment/archive_extraction_session.dart';
export 'src/arr_server/fulfillment/arr_download_poller.dart';
export 'src/arr_server/fulfillment/arr_fulfillment_coordinator.dart';
export 'src/arr_server/fulfillment/arr_job_worker_base.dart';
export 'src/arr_server/fulfillment/arr_request_matching.dart';
export 'src/arr_server/fulfillment/arr_runner_catalog_client.dart';
export 'src/arr_server/fulfillment/arr_runner_rpc_transport.dart';
export 'src/arr_server/fulfillment/host_matching.dart';
export 'src/arr_server/fulfillment/keigosub_client.dart';
export 'src/arr_server/fulfillment/webhook_dispatcher.dart';
export 'src/arr_server/http/arr_server_runtime.dart';
export 'src/arr_server/http/http_json.dart';
export 'src/arr_server/http/route_registry.dart';
export 'src/arr_server/storage/arr_core_schema.dart';
export 'src/arr_server/storage/arr_extension_repository_store.dart';
export 'src/arr_server/storage/arr_records.dart';
export 'src/arr_server/storage/fulfillment_request_repository.dart';
export 'src/arr_server/storage/job_queue_repository.dart';
export 'src/arr_server/storage/settings_repository.dart';
export 'src/files/archive_extractor.dart';
export 'src/files/archive_preflight.dart';
export 'src/files/zip_preflight.dart';
export 'src/fulfillment/media_stream_framing.dart';
export 'src/fulfillment/runner_rpc_models.dart';
export 'src/indexers/prowlarr_client.dart';
export 'src/indexers/qbittorrent_client.dart';
export 'src/indexers/remote_path_mapper.dart';
export 'src/indexers/sabnzbd_client.dart';
export 'src/security/setting_redaction.dart';
