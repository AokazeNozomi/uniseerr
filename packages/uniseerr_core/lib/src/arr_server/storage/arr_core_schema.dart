import 'package:sqlite3/sqlite3.dart';

/// Creates the shared `*arr` receiver core SQLite tables (`admin_account`,
/// `admin_sessions`, `app_settings`, `fulfillment_requests`, and `job_queue`)
/// and the due-job index used by both Inkarr and Phonarr.
void createArrCoreTables(Database database) {
  database
    ..execute('''
      CREATE TABLE admin_account (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        username TEXT NOT NULL,
        password_hash TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
    ''')
    ..execute('''
      CREATE TABLE admin_sessions (
        token_hash TEXT PRIMARY KEY,
        username TEXT NOT NULL,
        expires_at TEXT NOT NULL,
        created_at TEXT NOT NULL
      );
    ''')
    ..execute('''
      CREATE TABLE app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
    ''')
    ..execute('''
      CREATE TABLE fulfillment_requests (
        remote_request_id TEXT PRIMARY KEY,
        uniseerr_request_id INTEGER,
        provider_id TEXT NOT NULL,
        external_id TEXT NOT NULL,
        title TEXT NOT NULL,
        requested_by TEXT NOT NULL,
        requested_by_user_id INTEGER,
        status TEXT NOT NULL,
        progress_percent REAL NOT NULL DEFAULT 0,
        stage TEXT NOT NULL,
        message TEXT,
        error TEXT,
        library_external_id TEXT,
        download_client TEXT,
        download_id TEXT,
        is_adult INTEGER NOT NULL DEFAULT 0,
        translate_requested INTEGER NOT NULL DEFAULT 0 CHECK (translate_requested IN (0, 1)),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
    ''')
    ..execute('''
      CREATE TABLE job_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        job_type TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        status TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        max_attempts INTEGER NOT NULL DEFAULT 3,
        next_run_at TEXT NOT NULL,
        last_error TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
    ''')
    ..execute(
      'CREATE INDEX idx_job_queue_status_next_run '
      'ON job_queue (status, next_run_at);',
    );
}

/// Idempotently adds `translate_requested` to `fulfillment_requests` when
/// migrating older databases created before the column moved into
/// [createArrCoreTables].
void ensureTranslateRequestedColumn(Database database) {
  final columns = database.select('PRAGMA table_info(fulfillment_requests);');
  final hasColumn = columns.any((row) => row['name'] == 'translate_requested');
  if (!hasColumn) {
    database.execute(
      'ALTER TABLE fulfillment_requests '
      'ADD COLUMN translate_requested INTEGER NOT NULL DEFAULT 0 '
      'CHECK (translate_requested IN (0, 1));',
    );
  }
}
