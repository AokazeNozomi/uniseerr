import {
  ApiError,
  buildCommonIntegrations,
  createArrBaseApi,
  formatBytes,
  formatShortSha,
  isSafeHttpOrRelativeUrl,
  parseBooleanSetting,
  requestJson,
  type ArrIntegrationSummary,
  type RawSystemSummaryBase,
} from '@uniseerr/arr-ui';
import type {
  ActionResult,
  ExtraItem,
  ExtraKind,
  KeigoSubStatus,
  LibraryWork,
  LrcMode,
  PhonarrSettings,
  ScanLibraryResult,
  ShellQueueSnapshot,
  UpdateSettingsInput,
  WorkExtrasResponse,
} from './types';

export { ApiError, formatBytes, formatShortSha, isSafeHttpOrRelativeUrl };

interface RawLibraryItem {
  externalId: string;
  providerId: string;
  canonicalIds?: Record<string, string>;
  title: string;
  subtitle?: string;
  isAdult?: boolean;
  mediaServerHint?: string;
  coverUrl?: string | null;
  capabilitiesState?: Record<string, unknown>;
  updatedAt?: string;
}

interface RawActionResult {
  ok: boolean;
  message?: string;
  data?: Record<string, unknown>;
}

interface RawExtraFileEntry {
  relativePath: string;
  name: string;
  sizeBytes: number;
  isRasterImage: boolean;
  contentType: string;
}

interface RawQueueEntry {
  status?: string;
  payload?: {
    request?: {
      providerId?: unknown;
      externalId?: unknown;
    };
  };
}

interface RawRequestEntry {
  status?: string;
}

interface RawSystemSummary extends RawSystemSummaryBase {
  asmrDir?: string;
  jellyfinUrl?: string | null;
  jellyfinApiKeyConfigured?: boolean;
  keigosubUrl?: string | null;
  keigosubApiKeyConfigured?: boolean;
}

const TERMINAL_STATUSES = new Set([
  'cancelled',
  'canceled',
  'completed',
  'done',
  'error',
  'failed',
  'ready',
]);

const TEXT_EXTENSIONS = new Set([
  '.txt',
  '.md',
  '.lrc',
  '.vtt',
  '.srt',
  '.nfo',
  '.json',
  '.xml',
  '.csv',
]);

const AUDIO_EXTENSIONS = new Set([
  '.mp3',
  '.flac',
  '.wav',
  '.m4a',
  '.aac',
  '.ogg',
  '.opus',
  '.wma',
]);

function isTerminalStatus(status: string | undefined): boolean {
  if (!status) return false;
  return TERMINAL_STATUSES.has(status.trim().toLowerCase());
}

function getFileExtension(filename: string): string {
  const index = filename.lastIndexOf('.');
  if (index <= 0) return '';
  return filename.slice(index).toLowerCase();
}

function normalizeLrcMode(raw: unknown): LrcMode {
  if (typeof raw !== 'string') return 'none';
  const normalized = raw.trim().toLowerCase();
  if (normalized === 'bilingual') return 'bilingual';
  if (normalized === 'en-only' || normalized === 'en') return 'en-only';
  if (normalized === 'ja') return 'ja';
  return 'none';
}

export function normalizeKeigoSubStatus(
  raw: unknown,
  unknownNonEmptyFallback: KeigoSubStatus = 'none',
): KeigoSubStatus {
  if (typeof raw !== 'string') return 'none';
  const normalized = raw.trim().toLowerCase();
  if (!normalized) return 'none';
  switch (normalized) {
    case 'queued':
    case 'processing':
    case 'ready':
    case 'error':
    case 'unavailable':
    case 'none':
      return normalized;
    default:
      return unknownNonEmptyFallback;
  }
}

function withProviderIdQuery(url: string, providerId?: string): string {
  const trimmed = providerId?.trim();
  if (!trimmed) return url;
  const separator = url.includes('?') ? '&' : '?';
  return `${url}${separator}providerId=${encodeURIComponent(trimmed)}`;
}

function mapLibraryItem(raw: RawLibraryItem): LibraryWork {
  const cap = raw.capabilitiesState ?? {};
  const tags = Array.isArray(cap.tags)
    ? cap.tags.filter((tag): tag is string => typeof tag === 'string')
    : [];
  const voiceActors = Array.isArray(cap.voiceActors)
    ? cap.voiceActors.filter((actor): actor is string => typeof actor === 'string')
    : [];
  return {
    id: raw.externalId,
    providerId: raw.providerId,
    canonicalIds: raw.canonicalIds,
    title: raw.title,
    circle: raw.subtitle ?? null,
    workCode: raw.canonicalIds?.workCode ?? null,
    coverUrl: raw.coverUrl ?? null,
    isAdult: Boolean(raw.isAdult),
    voiceActors,
    trackCount: typeof cap.trackCount === 'number' ? cap.trackCount : 0,
    hasScripts: Boolean(cap.hasScripts),
    extrasCount: typeof cap.extrasCount === 'number' ? cap.extrasCount : 0,
    format: typeof cap.format === 'string' ? cap.format : null,
    lrcMode: normalizeLrcMode(cap.lrcMode),
    keigoSubStatus: normalizeKeigoSubStatus(cap.subtitlesStatus),
    keigoSubError: typeof cap.subtitlesError === 'string' ? cap.subtitlesError : null,
    tags,
    updatedAt: raw.updatedAt ?? null,
  };
}

function encodeRelativePath(relativePath: string): string {
  return relativePath
    .split('/')
    .filter((segment) => segment.length > 0)
    .map((segment) => encodeURIComponent(segment))
    .join('/');
}

function detectExtraKind(entry: RawExtraFileEntry): ExtraKind {
  if (entry.isRasterImage) return 'image';
  const contentType = entry.contentType.toLowerCase();
  const extension = getFileExtension(entry.name);
  if (contentType === 'application/pdf' || extension === '.pdf') {
    return 'pdf';
  }
  if (contentType.startsWith('text/') || TEXT_EXTENSIONS.has(extension)) {
    return 'text';
  }
  if (contentType.startsWith('audio/') || AUDIO_EXTENSIONS.has(extension)) {
    return 'audio';
  }
  return 'other';
}

function mapExtraEntry(
  workId: string,
  entry: RawExtraFileEntry,
  providerId?: string,
): ExtraItem {
  const fileUrl = withProviderIdQuery(
    `/api/v1/library/${encodeURIComponent(workId)}/extras/${encodeRelativePath(entry.relativePath)}`,
    providerId,
  );
  return {
    id: entry.relativePath,
    name: entry.name,
    kind: detectExtraKind(entry),
    mimeType: entry.contentType,
    sizeBytes: entry.sizeBytes,
    previewUrl: entry.isRasterImage ? fileUrl : null,
    downloadUrl: fileUrl,
  };
}

function buildIntegrations(summary: RawSystemSummary): ArrIntegrationSummary[] {
  const common = buildCommonIntegrations(summary);
  const webhookIndex = common.findIndex((item) => item.id === 'uniseerr-webhook');
  const phonarrOnly: ArrIntegrationSummary[] = [
    {
      id: 'jellyfin',
      name: 'Jellyfin',
      envVar: 'JELLYFIN_URL',
      configured: Boolean(summary.jellyfinUrl),
      enabled: Boolean(summary.jellyfinUrl && summary.jellyfinApiKeyConfigured),
      endpoint: summary.jellyfinUrl ?? null,
      note:
        summary.jellyfinUrl && !summary.jellyfinApiKeyConfigured ? 'JELLYFIN_API_KEY missing' : null,
    },
    {
      id: 'keigosub',
      name: 'KeigoSub',
      envVar: 'KEIGOSUB_URL',
      configured: Boolean(summary.keigosubUrl),
      enabled: Boolean(summary.keigosubUrl),
      endpoint: summary.keigosubUrl ?? null,
      note:
        summary.keigosubUrl && !summary.keigosubApiKeyConfigured
          ? 'Optional KEIGOSUB_API_KEY not set'
          : null,
    },
  ];
  if (webhookIndex === -1) {
    return [...common, ...phonarrOnly];
  }
  return [...common.slice(0, webhookIndex), ...phonarrOnly, ...common.slice(webhookIndex)];
}

function mapSettings(summary: RawSystemSummary, settings: Record<string, string>): PhonarrSettings {
  const defaultLrcMode =
    settings.defaultLrcMode === 'en-only' || settings.defaultLrcMode === 'en'
      ? 'en-only'
      : 'bilingual';

  return {
    libraryPath: summary.asmrDir ?? '/data/media/asmr',
    downloadsPath: summary.dataDir ?? '/data',
    doujinshiPath: summary.doujinshiDir ?? '/data/doujinshi',
    preferLossless: parseBooleanSetting(settings.preferLossless, true),
    transcodeWavToFlac: parseBooleanSetting(settings.transcodeWavToFlac, true),
    defaultLrcMode,
    integrations: buildIntegrations(summary),
  };
}

function serializeSettingsInput(input: UpdateSettingsInput): Record<string, string> {
  const serialized: Record<string, string> = {};
  if (input.preferLossless !== undefined) {
    serialized.preferLossless = String(input.preferLossless);
  }
  if (input.transcodeWavToFlac !== undefined) {
    serialized.transcodeWavToFlac = String(input.transcodeWavToFlac);
  }
  if (input.defaultLrcMode !== undefined) {
    serialized.defaultLrcMode = input.defaultLrcMode;
  }
  return serialized;
}

const baseApi = createArrBaseApi();

export const api = {
  ...baseApi,

  async getLibrary(): Promise<LibraryWork[]> {
    const payload = await requestJson<{ items?: RawLibraryItem[] }>('/api/v1/library');
    return (payload.items ?? []).map(mapLibraryItem);
  },

  async scanLibrary(): Promise<ScanLibraryResult> {
    const raw = await requestJson<{ ok?: boolean; scannedWorks?: number }>(
      '/api/v1/library/scan',
      { method: 'POST' },
    );
    return {
      ok: Boolean(raw.ok),
      scannedWorks: typeof raw.scannedWorks === 'number' ? raw.scannedWorks : 0,
    };
  },

  async getShellQueueSnapshot(): Promise<ShellQueueSnapshot> {
    const [queuePayload, requestsPayload] = await Promise.all([
      requestJson<{ items?: RawQueueEntry[] }>('/api/v1/queue'),
      requestJson<{ items?: RawRequestEntry[] }>('/api/v1/requests'),
    ]);
    const activeJobs = (queuePayload.items ?? []).filter((job) => !isTerminalStatus(job.status));
    const activeRequests = (requestsPayload.items ?? []).filter(
      (request) => !isTerminalStatus(request.status),
    );
    const queuedKeys = new Set<string>();
    for (const job of activeJobs) {
      const req = job.payload?.request;
      if (
        req &&
        typeof req.providerId === 'string' &&
        req.providerId.trim() &&
        typeof req.externalId === 'string' &&
        req.externalId.trim()
      ) {
        queuedKeys.add(`${req.providerId}:${req.externalId}`);
      }
    }
    return {
      queueCount: activeJobs.length + activeRequests.length,
      queuedKeys,
    };
  },

  async generateSubtitles(workId: string, providerId?: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      withProviderIdQuery(
        `/api/v1/library/${encodeURIComponent(workId)}/actions/generate_subtitles`,
        providerId,
      ),
      { method: 'POST' },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      status: typeof raw.data?.status === 'string' ? raw.data.status : null,
      lrcMode: null,
    };
  },

  async setLrcMode(
    workId: string,
    lrcMode: 'en-only' | 'bilingual',
    providerId?: string,
  ): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      withProviderIdQuery(
        `/api/v1/library/${encodeURIComponent(workId)}/actions/set_lrc_mode`,
        providerId,
      ),
      {
        method: 'POST',
        body: JSON.stringify({ lrcMode }),
      },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      status: null,
      lrcMode:
        raw.data?.lrcMode !== undefined ? normalizeLrcMode(raw.data.lrcMode) : lrcMode,
    };
  },

  async getWorkExtras(workId: string, providerId?: string): Promise<WorkExtrasResponse> {
    const payload = await requestJson<{ items?: RawExtraFileEntry[] }>(
      withProviderIdQuery(
        `/api/v1/library/${encodeURIComponent(workId)}/extras`,
        providerId,
      ),
    );
    const items = (payload.items ?? []).map((entry) => mapExtraEntry(workId, entry, providerId));
    return {
      workId,
      items,
      cbzDownloadUrl: withProviderIdQuery(
        `/api/v1/library/${encodeURIComponent(workId)}/extras/export.cbz`,
        providerId,
      ),
      canSaveToDoujinshi: true,
    };
  },

  async exportExtrasCbz(workId: string, providerId?: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      withProviderIdQuery(
        `/api/v1/library/${encodeURIComponent(workId)}/actions/export_extras_cbz`,
        providerId,
      ),
      { method: 'POST' },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      fileName: typeof raw.data?.fileName === 'string' ? raw.data.fileName : null,
    };
  },

  async getSettings(): Promise<PhonarrSettings> {
    const [summary, settings] = await Promise.all([
      baseApi.getSystemSummary<RawSystemSummary>(),
      baseApi.getRawSettings(),
    ]);
    return mapSettings(summary, settings);
  },

  async updateSettings(input: UpdateSettingsInput): Promise<PhonarrSettings> {
    const settings = await baseApi.updateRawSettings(serializeSettingsInput(input));
    const summary = await baseApi.getSystemSummary<RawSystemSummary>();
    return mapSettings(summary, settings);
  },
};
