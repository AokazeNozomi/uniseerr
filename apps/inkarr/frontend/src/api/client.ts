import {
  ApiError,
  buildCommonIntegrations,
  createArrBaseApi,
  isSafeHttpOrRelativeUrl,
  parseBooleanSetting,
  requestJson,
  type RawSystemSummaryBase,
} from '@uniseerr/arr-ui';
import type {
  ActionResult,
  ChapterCheckSummary,
  ChapterSingleCheckResult,
  HydrationStatus,
  InkarrSettings,
  IntegrationSummary,
  LibraryWork,
  UpdateSettingsInput,
} from './types';

export { ApiError, isSafeHttpOrRelativeUrl };

interface RawLibraryItem {
  externalId: string;
  providerId?: string;
  canonicalIds?: Record<string, string>;
  title: string;
  subtitle?: string;
  isAdult?: boolean;
  mediaServerHint?: string;
  coverRef?: string;
  coverUrl?: string;
  capabilitiesState?: Record<string, unknown>;
  updatedAt?: string;
}

interface RawActionResult {
  ok: boolean;
  message?: string;
  scannedWorks?: number;
  data?: Record<string, unknown>;
}

interface RawInkarrSystemSummary extends RawSystemSummaryBase {
  mangaDir?: string;
  komgaUrl?: string | null;
  komgaApiKeyConfigured?: boolean;
  komgaUsernameConfigured?: boolean;
  komgaPasswordConfigured?: boolean;
  komgaLibraryId?: string | null;
}

const LIBRARY_PAGE_LIMIT = 50;
const MAX_LIBRARY_PAGES = 200;

function hasNonEmptyString(value: unknown): value is string {
  return typeof value === 'string' && value.trim().length > 0;
}

function normalizeHydrationStatus(cap: Record<string, unknown>): HydrationStatus {
  if (hasNonEmptyString(cap.hydratedSource) || hasNonEmptyString(cap.hydratedExternalId)) {
    return 'hydrated';
  }
  const rawStatus = cap.hydrationStatus;
  if (typeof rawStatus === 'string') {
    const normalized = rawStatus.trim().toLowerCase();
    switch (normalized) {
      case 'hydrated':
      case 'ready':
      case 'complete':
      case 'completed':
        return 'hydrated';
      case 'pending':
      case 'queued':
      case 'processing':
        return 'pending';
      case 'error':
      case 'failed':
        return 'error';
      case 'unmatched':
        return 'unmatched';
      case 'missing':
      case 'none':
      default:
        return 'missing';
    }
  }
  if (cap.hydrated === true || cap.anilistHydrated === true) {
    return 'hydrated';
  }
  return 'missing';
}

function mapLibraryItem(raw: RawLibraryItem): LibraryWork {
  const cap = raw.capabilitiesState ?? {};
  const tags = Array.isArray(cap.tags)
    ? cap.tags.filter((tag): tag is string => typeof tag === 'string')
    : [];
  const authors = Array.isArray(cap.authors)
    ? cap.authors.filter((author): author is string => hasNonEmptyString(author))
    : [];
  const author =
    authors.length > 0
      ? authors.join(', ')
      : hasNonEmptyString(cap.author)
        ? cap.author
        : (raw.subtitle ?? null);
  const canonicalIds =
    raw.canonicalIds && typeof raw.canonicalIds === 'object' ? raw.canonicalIds : {};

  return {
    id: raw.externalId,
    providerId: raw.providerId ?? 'local',
    title: raw.title,
    author,
    canonicalIds,
    relativePath: hasNonEmptyString(cap.relativePath) ? cap.relativePath : null,
    chapterCount: typeof cap.chapterCount === 'number' ? cap.chapterCount : 0,
    pageCount: typeof cap.pageCount === 'number' ? cap.pageCount : 0,
    format: typeof cap.format === 'string' ? cap.format : null,
    isAdult: Boolean(raw.isAdult),
    hydrationStatus: normalizeHydrationStatus(cap),
    hydrationError: typeof cap.hydrationError === 'string' ? cap.hydrationError : null,
    hasComicInfo: Boolean(cap.hasComicInfo),
    coverUrl:
      raw.coverUrl ??
      (hasNonEmptyString(raw.coverRef)
        ? `/api/v1/catalog/cover/${encodeURIComponent(raw.coverRef.trim())}`
        : null),
    tags,
    monitored: Boolean(cap.monitored),
    seriesStatus: hasNonEmptyString(cap.seriesStatus) ? cap.seriesStatus : null,
    lastChapterCheckAt: hasNonEmptyString(cap.lastChapterCheckAt)
      ? cap.lastChapterCheckAt
      : null,
    nextChapterCheckAt: hasNonEmptyString(cap.nextChapterCheckAt)
      ? cap.nextChapterCheckAt
      : null,
    updatedAt: raw.updatedAt ?? null,
  };
}

function buildIntegrations(summary: RawInkarrSystemSummary): IntegrationSummary[] {
  const hasKomgaUrl = Boolean(summary.komgaUrl);
  const hasKomgaLibraryId = hasNonEmptyString(summary.komgaLibraryId);
  const hasKomgaAuth = Boolean(
    summary.komgaApiKeyConfigured ||
      (summary.komgaUsernameConfigured && summary.komgaPasswordConfigured),
  );
  const komgaEnabled = hasKomgaUrl && hasKomgaLibraryId && hasKomgaAuth;
  const komgaMissing: string[] = [];
  if (hasKomgaUrl) {
    if (!hasKomgaLibraryId) komgaMissing.push('KOMGA_LIBRARY_ID');
    if (!hasKomgaAuth) komgaMissing.push('KOMGA_API_KEY or KOMGA_USERNAME/KOMGA_PASSWORD');
  }
  const komgaNote = komgaMissing.length > 0 ? `${komgaMissing.join(' and ')} missing` : null;
  const komgaStatus =
    hasKomgaUrl && !komgaEnabled
      ? !hasKomgaLibraryId
        ? 'Incomplete'
        : 'Missing Secret'
      : undefined;

  const common = buildCommonIntegrations(summary);
  const komga: IntegrationSummary = {
    id: 'komga',
    name: 'Komga',
    envVar: 'KOMGA_URL',
    configured: hasKomgaUrl,
    enabled: komgaEnabled,
    endpoint: summary.komgaUrl ?? null,
    status: komgaStatus,
    note: komgaNote,
  };
  const webhookIndex = common.findIndex((item) => item.id === 'uniseerr-webhook');
  if (webhookIndex === -1) {
    return [...common, komga];
  }
  return [...common.slice(0, webhookIndex), komga, ...common.slice(webhookIndex)];
}

const ALLOWED_MONITOR_INTERVAL_DAYS = new Set([0, 3, 7, 14, 30]);

function parseMonitorIntervalDays(raw: string | undefined): number {
  if (!raw) return 7;
  const parsed = Number.parseInt(raw.trim(), 10);
  return ALLOWED_MONITOR_INTERVAL_DAYS.has(parsed) ? parsed : 7;
}

function mapSettings(
  summary: RawInkarrSystemSummary,
  settings: Record<string, string>,
): InkarrSettings {
  return {
    mangaPath: summary.mangaDir ?? '/data/media/manga',
    doujinshiPath: summary.doujinshiDir ?? '/data/doujinshi',
    autoHydrateAniList: parseBooleanSetting(settings.autoHydrateAniList, true),
    chapterMonitorIntervalDays: parseMonitorIntervalDays(settings.chapterMonitorIntervalDays),
    autoMonitorManga: parseBooleanSetting(settings.autoMonitorManga, false),
    integrations: buildIntegrations(summary),
  };
}

function serializeSettingsInput(input: UpdateSettingsInput): Record<string, string> {
  const serialized: Record<string, string> = {};
  if (input.autoHydrateAniList !== undefined) {
    serialized.autoHydrateAniList = String(input.autoHydrateAniList);
  }
  if (input.chapterMonitorIntervalDays !== undefined) {
    serialized.chapterMonitorIntervalDays = String(input.chapterMonitorIntervalDays);
  }
  if (input.autoMonitorManga !== undefined) {
    serialized.autoMonitorManga = String(input.autoMonitorManga);
  }
  return serialized;
}

const baseApi = createArrBaseApi();
const {
  getSystemSummary: _getSystemSummary,
  getRawSettings: _getRawSettings,
  updateRawSettings: _updateRawSettings,
  ...commonApi
} = baseApi;

export const api = {
  ...commonApi,

  async getLibrary(signal?: AbortSignal): Promise<LibraryWork[]> {
    const allItems: LibraryWork[] = [];
    const seen = new Set<string>();
    for (let page = 1; page <= MAX_LIBRARY_PAGES; page += 1) {
      const payload = await requestJson<{ items?: RawLibraryItem[] }>(
        `/api/v1/library?page=${page}&limit=${LIBRARY_PAGE_LIMIT}`,
        signal ? { signal } : undefined,
      );
      const batch = payload.items ?? [];
      let added = 0;
      for (const rawItem of batch) {
        const work = mapLibraryItem(rawItem);
        const key = `${work.providerId}:${work.id}`;
        if (seen.has(key)) {
          continue;
        }
        seen.add(key);
        allItems.push(work);
        added += 1;
      }
      if (batch.length < LIBRARY_PAGE_LIMIT || added === 0) {
        break;
      }
    }
    return allItems;
  },

  async scanLibrary(): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>('/api/v1/library/scan', {
      method: 'POST',
    });
    const scannedWorks =
      typeof raw.scannedWorks === 'number'
        ? raw.scannedWorks
        : typeof raw.data?.scannedWorks === 'number'
          ? raw.data.scannedWorks
          : null;
    return {
      ok: raw.ok,
      message:
        raw.message ??
        (scannedWorks !== null ? `Library scan completed (${scannedWorks} works).` : null),
      status: typeof raw.data?.status === 'string' ? raw.data.status : null,
      scannedWorks,
      data: raw.data,
    };
  },

  async hydrateLibraryWork(workId: string, providerId?: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/actions/hydrate`,
      {
        method: 'POST',
        body: JSON.stringify(providerId ? { providerId } : {}),
      },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      status: typeof raw.data?.hydrationStatus === 'string' ? raw.data.hydrationStatus : null,
      data: raw.data,
    };
  },

  async reinjectComicInfo(workId: string, providerId?: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/actions/reinject_comicinfo`,
      {
        method: 'POST',
        body: JSON.stringify(providerId ? { providerId } : {}),
      },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      status: typeof raw.data?.status === 'string' ? raw.data.status : null,
      data: raw.data,
    };
  },

  async setWorkMonitoring(
    workId: string,
    monitored: boolean,
    providerId?: string,
  ): Promise<LibraryWork> {
    const query = providerId ? `?providerId=${encodeURIComponent(providerId)}` : '';
    const raw = await requestJson<RawLibraryItem>(
      `/api/v1/library/${encodeURIComponent(workId)}/monitoring${query}`,
      {
        method: 'PATCH',
        body: JSON.stringify({ monitored }),
      },
    );
    return mapLibraryItem(raw);
  },

  async checkWorkUpdates(
    workId: string,
    providerId?: string,
  ): Promise<ChapterSingleCheckResult> {
    const query = providerId ? `?providerId=${encodeURIComponent(providerId)}` : '';
    return requestJson<ChapterSingleCheckResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/check-updates${query}`,
      {
        method: 'POST',
        body: '{}',
      },
    );
  },

  async checkDueUpdates(): Promise<ChapterCheckSummary> {
    return requestJson<ChapterCheckSummary>('/api/v1/library/check-updates', {
      method: 'POST',
      body: '{}',
    });
  },

  async getSettings(): Promise<InkarrSettings> {
    const [summary, settings] = await Promise.all([
      baseApi.getSystemSummary<RawInkarrSystemSummary>(),
      baseApi.getRawSettings(),
    ]);
    return mapSettings(summary, settings);
  },

  async updateSettings(input: UpdateSettingsInput): Promise<InkarrSettings> {
    const settings = await baseApi.updateRawSettings(serializeSettingsInput(input));
    const summary = await baseApi.getSystemSummary<RawInkarrSystemSummary>();
    return mapSettings(summary, settings);
  },
};
