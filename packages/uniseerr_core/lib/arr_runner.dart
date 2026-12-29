/// Shared runner sidecar runtime primitives for Inkarr and Phonarr runners.
///
/// This entrypoint is intentionally separate from `uniseerr_core.dart` and
/// must NEVER be imported by the pure-API `apps/uniseerr` portal.
library;

export 'src/arr_runner/arr_runner_rpc_server.dart';
export 'src/arr_runner/artifact_stage_helpers.dart';
export 'src/arr_runner/async_serial_queue.dart';
export 'src/arr_runner/file_artifact_stage_store.dart';
export 'src/arr_runner/host_policy.dart';
export 'src/arr_runner/outbound_http_executor.dart';
export 'src/arr_runner/runner_media_fetcher.dart';
export 'src/files/zip_preflight.dart';
export 'src/fulfillment/media_stream_framing.dart';
export 'src/fulfillment/runner_rpc_models.dart';
export 'src/security/extension_cookie_jar.dart';
export 'src/security/http_io_helpers.dart'
    show
        MultiHeaderStreamedResponse,
        maxBufferedRequestBodyBytes,
        readBoundedRequestBody;
export 'src/security/setting_redaction.dart';
