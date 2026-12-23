export interface AuthStatus {
  initialized: boolean;
  authenticated: boolean;
  username?: string | null;
  authMode?: string | null;
  authKind?: string | null;
}

export interface CredentialsInput {
  username: string;
  password: string;
}

export type KeigoSubStatus =
  | 'none'
  | 'queued'
  | 'processing'
  | 'ready'
  | 'error'
  | 'unavailable';

export type LrcMode = 'en-only' | 'bilingual' | 'ja' | 'none';

export interface LibraryWork {
  id: string;
  title: string;
  circle?: string | null;
  workCode?: string | null;
  trackCount: number;
  hasScripts: boolean;
  extrasCount: number;
  format?: string | null;
  coverUrl?: string | null;
  lrcMode: LrcMode;
  keigoSubStatus: KeigoSubStatus;
  keigoSubError?: string | null;
  tags: string[];
  updatedAt?: string | null;
}

export type ExtraKind = 'image' | 'text' | 'pdf' | 'other';

export interface ExtraItem {
  id: string;
  name: string;
  kind: ExtraKind;
  mimeType: string;
  sizeBytes: number;
  previewUrl?: string | null;
  downloadUrl: string;
}

export interface WorkExtrasResponse {
  workId: string;
  items: ExtraItem[];
  cbzDownloadUrl?: string | null;
  canSaveToDoujinshi: boolean;
}

export interface ActionResult {
  ok: boolean;
  message?: string | null;
  status?: string | null;
  lrcMode?: LrcMode | null;
  fileName?: string | null;
}

export type JobStatus = 'queued' | 'running' | 'completed' | 'failed' | 'cancelled';

export interface QueueJob {
  id: string;
  title: string;
  kind: string;
  status: JobStatus | string;
  progress?: number | null;
  message?: string | null;
  createdAt?: string | null;
  updatedAt?: string | null;
}

export interface MediaRequest {
  id: string;
  title: string;
  source?: string | null;
  workCode?: string | null;
  status: string;
  progressPercent?: number | null;
  stage?: string | null;
  message?: string | null;
  error?: string | null;
  updatedAt?: string | null;
}

export interface ReleaseSearchResult {
  id: string;
  indexerId: number;
  title: string;
  indexer: string;
  protocol: string;
  sizeBytes: number;
  seeders?: number | null;
  downloadUrl?: string | null;
  infoUrl?: string | null;
}

export interface ExtensionRepo {
  id: string;
  name: string;
  indexUrl: string;
  enabled: boolean;
  lastSyncedAt?: string | null;
  createdAt?: string | null;
}

export type ExtensionTrustStatus =
  | 'pending_approval'
  | 'digest_changed'
  | 'approved'
  | 'disabled';

export type JpProxyPolicy = 'never' | 'fallback_403_451' | 'always';

export interface ExtensionBundle {
  id: string;
  repoId: string;
  name: string;
  version: string;
  description?: string | null;
  sha256: string;
  previousSha256?: string | null;
  allowedHosts: string[];
  jpProxyPolicy: JpProxyPolicy | string;
  trustStatus: ExtensionTrustStatus;
  bundleUrl: string;
  installed: boolean;
  enabled: boolean;
  contentRating?: string | null;
  capabilities: string[];
  updatedAt?: string | null;
}

export interface IntegrationSummary {
  id: string;
  name: string;
  envVar?: string | null;
  configured: boolean;
  enabled: boolean;
  endpoint?: string | null;
  status?: string | null;
  note?: string | null;
}

export interface PhonarrSettings {
  libraryPath: string;
  downloadsPath: string;
  doujinshiPath: string;
  preferLossless: boolean;
  transcodeWavToFlac: boolean;
  defaultLrcMode: 'en-only' | 'bilingual';
  runnerHealthy?: boolean | null;
  integrations: IntegrationSummary[];
}

export interface UpdateSettingsInput {
  preferLossless?: boolean;
  transcodeWavToFlac?: boolean;
  defaultLrcMode?: 'en-only' | 'bilingual';
}
