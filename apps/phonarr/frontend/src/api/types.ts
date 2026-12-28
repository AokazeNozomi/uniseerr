export type {
  ArrAuthStatus as AuthStatus,
  ArrBaseMediaRequest as MediaRequest,
  ArrBaseQueueJob as QueueJob,
  ArrBaseReleaseSearchResult as ReleaseSearchResult,
  ArrCredentialsInput as CredentialsInput,
  ArrExtensionBundle as ExtensionBundle,
  ArrExtensionRepo as ExtensionRepo,
  ArrExtensionTrustStatus as ExtensionTrustStatus,
  ArrIntegrationSummary as IntegrationSummary,
} from '@uniseerr/arr-ui';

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
  providerId: string;
  canonicalIds?: Record<string, string>;
  title: string;
  circle?: string | null;
  workCode?: string | null;
  coverUrl?: string | null;
  isAdult?: boolean;
  voiceActors?: string[];
  trackCount: number;
  hasScripts: boolean;
  extrasCount: number;
  format?: string | null;
  lrcMode: LrcMode;
  keigoSubStatus: KeigoSubStatus;
  keigoSubError?: string | null;
  tags: string[];
  updatedAt?: string | null;
}

export interface ScanLibraryResult {
  ok: boolean;
  scannedWorks: number;
}

export type ExtraKind = 'image' | 'text' | 'audio' | 'pdf' | 'other';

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

export interface PhonarrSettings {
  libraryPath: string;
  downloadsPath: string;
  doujinshiPath: string;
  preferLossless: boolean;
  transcodeWavToFlac: boolean;
  defaultLrcMode: 'en-only' | 'bilingual';
  integrations: import('@uniseerr/arr-ui').ArrIntegrationSummary[];
}

export interface UpdateSettingsInput {
  preferLossless?: boolean;
  transcodeWavToFlac?: boolean;
  defaultLrcMode?: 'en-only' | 'bilingual';
}

export interface ShellQueueSnapshot {
  queueCount: number;
  queuedKeys: ReadonlySet<string>;
}
