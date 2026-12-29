import type {
  ArrAuthStatus,
  ArrBaseCreateRequestInput,
  ArrBaseMediaRequest,
  ArrBaseQueueJob,
  ArrBaseReleaseSearchResult,
  ArrCredentialsInput,
  ArrExtensionBundle,
  ArrExtensionRepo,
  ArrExtensionTrustStatus,
  ArrIntegrationSummary,
} from '@uniseerr/arr-ui';

export type AuthStatus = ArrAuthStatus;
export type CredentialsInput = ArrCredentialsInput;

export type HydrationStatus =
  | 'hydrated'
  | 'pending'
  | 'missing'
  | 'error'
  | 'unmatched';

export interface LibraryWork {
  id: string;
  providerId: string;
  title: string;
  author?: string | null;
  canonicalIds: Record<string, string>;
  relativePath?: string | null;
  chapterCount: number;
  pageCount: number;
  format?: string | null;
  isAdult: boolean;
  hydrationStatus: HydrationStatus;
  hydrationError?: string | null;
  hasComicInfo: boolean;
  coverUrl?: string | null;
  tags: string[];
  monitored: boolean;
  seriesStatus?: string | null;
  lastChapterCheckAt?: string | null;
  nextChapterCheckAt?: string | null;
  updatedAt?: string | null;
}

export interface ChapterCheckSummary {
  checked: number;
  enqueued: number;
  skipped: number;
  rateLimitedExtensions: string[];
}

export interface ChapterSingleCheckResult {
  checked: number;
  enqueued: number;
  skipped: number;
  newChapters: number;
  rateLimited?: boolean;
  seriesStatus?: string | null;
  reason?: string | null;
}

export interface ActionResult {
  ok: boolean;
  message?: string | null;
  status?: string | null;
  scannedWorks?: number | null;
  data?: Record<string, unknown>;
}

export type JobStatus = 'queued' | 'running' | 'completed' | 'failed' | 'cancelled';

export type QueueJob = ArrBaseQueueJob;
export type MediaRequest = ArrBaseMediaRequest;
export type ReleaseSearchResult = ArrBaseReleaseSearchResult;
export type CreateRequestInput = ArrBaseCreateRequestInput;

export type ExtensionEcosystem = 'aidoku' | 'paperback' | 'mangayomi' | 'tachi';

export const EXTENSION_ECOSYSTEMS: readonly ExtensionEcosystem[] = [
  'aidoku',
  'paperback',
  'mangayomi',
  'tachi',
] as const;

export type ExtensionRepo = ArrExtensionRepo;
export type ExtensionTrustStatus = ArrExtensionTrustStatus;
export type ExtensionBundle = ArrExtensionBundle;
export type IntegrationSummary = ArrIntegrationSummary;

export interface InkarrSettings {
  mangaPath: string;
  doujinshiPath: string;
  autoHydrateAniList: boolean;
  chapterMonitorIntervalDays: number;
  autoMonitorManga: boolean;
  integrations: IntegrationSummary[];
}

export interface UpdateSettingsInput {
  autoHydrateAniList?: boolean;
  chapterMonitorIntervalDays?: number;
  autoMonitorManga?: boolean;
}
