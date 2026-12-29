/// Shared security, storage, file/path, Fulfillment Protocol v1, and OpenAPI
/// parity foundation for UniSeerr, Inkarr, and Phonarr.
library;

export 'src/errors/domain_errors.dart';
export 'src/files/atomic_fs.dart';
export 'src/files/image_magic.dart';
export 'src/files/path_safety.dart';
export 'src/fulfillment/fulfillment_client.dart';
export 'src/fulfillment/fulfillment_models.dart';
export 'src/fulfillment/json_readers.dart' show stringKeyMap;
export 'src/http/error_response.dart';
export 'src/http/http_json.dart';
export 'src/openapi/route_coverage.dart';
export 'src/openapi/swagger_docs_handler.dart';
export 'src/security/argon2_ffi.dart';
export 'src/security/async_serial_queue.dart';
export 'src/security/concurrency_gate.dart';
export 'src/security/constant_time.dart';
export 'src/security/extension_cookie_jar.dart';
export 'src/security/host_pacer.dart';
export 'src/security/http_io_helpers.dart'
    show extractSetCookieHeaders, splitSetCookieHeader;
export 'src/security/ip_policy.dart';
export 'src/security/proxy_http_client.dart';
export 'src/security/proxy_trust.dart';
export 'src/security/public_http_client.dart';
export 'src/security/rate_limiter.dart';
export 'src/security/secret_redactor.dart';
export 'src/security/service_http_client.dart';
export 'src/security/shelf_security_middleware.dart';
export 'src/security/url_policy.dart';
export 'src/storage/settings_repository.dart';
export 'src/storage/sqlite_helpers.dart';
export 'src/storage/ttl_cache.dart';
