import { requestJson } from './http';

export const ARR_UNAUTHORIZED_EVENT = 'arr:unauthorized';

function isAuthPath(path: string): boolean {
  let pathname = path;
  if (path.includes('://')) {
    try {
      pathname = new URL(path).pathname;
    } catch {
      pathname = path;
    }
  } else {
    const queryIndex = path.indexOf('?');
    const hashIndex = path.indexOf('#');
    const cutoff =
      queryIndex === -1
        ? hashIndex
        : hashIndex === -1
          ? queryIndex
          : Math.min(queryIndex, hashIndex);
    if (cutoff !== -1) {
      pathname = path.slice(0, cutoff);
    }
  }
  return pathname.startsWith('/api/v1/auth/');
}

function dispatchUnauthorizedIfProtected(path: string): void {
  if (typeof window === 'undefined' || isAuthPath(path)) {
    return;
  }
  window.dispatchEvent(new CustomEvent(ARR_UNAUTHORIZED_EVENT));
}

export function arrRequestJson<T>(path: string, init: RequestInit = {}): Promise<T> {
  return requestJson<T>(path, init, { onUnauthorized: dispatchUnauthorizedIfProtected });
}

export interface FetchPaginatedLibraryOptions<TItem, TRaw = unknown> {
  mapItem: (raw: TRaw) => TItem;
  getKey: (item: TItem) => string;
  pageLimit?: number;
  maxPages?: number;
  signal?: AbortSignal;
}

export async function fetchPaginatedLibrary<TItem, TRaw = unknown>({
  mapItem,
  getKey,
  pageLimit = 200,
  maxPages = 50,
  signal,
}: FetchPaginatedLibraryOptions<TItem, TRaw>): Promise<TItem[]> {
  const allItems: TItem[] = [];
  const seen = new Set<string>();
  for (let page = 1; page <= maxPages; page += 1) {
    const payload = await arrRequestJson<{ items?: TRaw[] }>(
      `/api/v1/library?page=${page}&limit=${pageLimit}`,
      signal ? { signal } : undefined,
    );
    const batch = payload.items ?? [];
    let added = 0;
    for (const rawItem of batch) {
      const item = mapItem(rawItem);
      const key = getKey(item);
      if (seen.has(key)) {
        continue;
      }
      seen.add(key);
      allItems.push(item);
      added += 1;
    }
    if (batch.length < pageLimit || added === 0) {
      break;
    }
  }
  return allItems;
}

export interface ArrAuthStatus {
  initialized: boolean;
  authenticated: boolean;
  username?: string | null;
  authMode?: string | null;
  authKind?: string | null;
}

export interface ArrCredentialsInput {
  username: string;
  password: string;
}

export interface ArrIntegrationSummary {
  id: string;
  name: string;
  envVar?: string | null;
  configured: boolean;
  enabled: boolean;
  endpoint?: string | null;
  status?: string | null;
  note?: string | null;
}

export interface RawSystemSummaryBase {
  configDir?: string;
  dataDir?: string;
  doujinshiDir?: string;
  authMode?: string;
  runnerUrl?: string | null;
  runnerTokenConfigured?: boolean;
  prowlarrUrl?: string | null;
  prowlarrApiKeyConfigured?: boolean;
  sabnzbdUrl?: string | null;
  sabnzbdApiKeyConfigured?: boolean;
  qbittorrentUrl?: string | null;
  qbittorrentUsernameConfigured?: boolean;
  qbittorrentPasswordConfigured?: boolean;
  webhookUrl?: string | null;
  webhookSecretConfigured?: boolean;
}

export type ArrExtensionTrustStatus =
  | 'pending_approval'
  | 'digest_changed'
  | 'approved'
  | 'disabled';

export interface ArrExtensionRepo {
  id: string;
  name: string;
  indexUrl: string;
  ecosystem?: string;
  enabled: boolean;
  lastSyncedAt?: string | null;
  createdAt?: string | null;
  synced?: number;
  syncError?: string;
}

export interface ArrExtensionBundle {
  id: string;
  repoId: string;
  name: string;
  version: string;
  ecosystem?: string;
  description?: string | null;
  sha256: string;
  previousSha256?: string | null;
  allowedHosts?: string[];
  jpProxyPolicy?: string;
  trustStatus: ArrExtensionTrustStatus;
  bundleUrl: string;
  installed: boolean;
  enabled: boolean;
  contentRating?: string | null;
  languages?: string[];
  apiFamily?: string | null;
  capabilities: string[];
  settings?: Record<string, unknown>;
  updatedAt?: string | null;
}

export interface ArrBaseQueueJob {
  id: string;
  title: string;
  kind: string;
  status: string;
  mediaKey?: string | null;
  progress?: number;
  message?: string | null;
  createdAt?: string | null;
  updatedAt?: string | null;
}

export interface ArrBaseMediaRequest {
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

export interface ArrBaseReleaseSearchResult {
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

export interface ArrBaseCreateRequestInput {
  externalId: string;
  title: string;
  requestedBy: string;
  providerId?: string;
  sourceUrl?: string | null;
  translate?: boolean;
  releaseOverride?: { guid: string; indexerId: number };
  options?: Record<string, unknown>;
}

interface RawAuthStatus {
  authMode?: string;
  setupRequired: boolean;
  authenticated: boolean;
  username?: string;
  authKind?: string;
}

interface RawAuthSession {
  authenticated: boolean;
  username?: string;
  expiresAt?: string;
}

interface RawJobRecord {
  id: number | string;
  jobType: string;
  payload?: Record<string, unknown>;
  status: string;
  attempts?: number;
  maxAttempts?: number;
  nextRunAt?: string;
  lastError?: string;
  createdAt?: string;
  updatedAt?: string;
}

interface RawRequestStatus {
  remoteRequestId: string;
  title?: string;
  status: string;
  progressPercent?: number;
  stage?: string;
  message?: string;
  error?: string;
  libraryExternalId?: string;
  updatedAt?: string;
}

interface RawReleaseCandidate {
  guid: string;
  indexerId: number;
  indexerName?: string;
  title: string;
  sizeBytes: number;
  protocol: string;
  seeders?: number;
  ageDays?: number;
  downloadUrl?: string;
  infoUrl?: string;
}

interface RawExtensionRepository {
  id: string;
  name: string;
  indexUrl: string;
  ecosystem?: string;
  enabled: boolean;
  lastSyncedAt?: string;
  createdAt?: string;
  synced?: number;
  syncError?: string;
}

interface RawInstalledExtension {
  id: string;
  repoId: string;
  name: string;
  version: string;
  ecosystem?: string;
  downloadUrl: string;
  sha256: string;
  approvedSha256?: string;
  status: ArrExtensionTrustStatus;
  allowedHosts?: string[];
  jpProxyPolicy?: string;
  contentRating?: string;
  languages?: string[];
  apiFamily?: string;
  capabilities?: string[];
  settings?: Record<string, unknown>;
  installed?: boolean;
  updatedAt?: string;
}

interface RawSettingsResponse {
  settings?: Record<string, string>;
}

function withSignal(init: RequestInit | undefined, signal?: AbortSignal): RequestInit | undefined {
  if (!signal) return init;
  return { ...init, signal };
}

function mapJobRecord(raw: RawJobRecord): ArrBaseQueueJob {
  const payload = raw.payload ?? {};
  const nestedRequest =
    payload.request && typeof payload.request === 'object'
      ? (payload.request as Record<string, unknown>)
      : null;
  const title =
    (typeof nestedRequest?.title === 'string' && nestedRequest.title.trim()) ||
    (typeof payload.remoteRequestId === 'string' && payload.remoteRequestId.trim()) ||
    raw.jobType;
  const attemptsMessage =
    typeof raw.attempts === 'number' && raw.attempts > 0 && typeof raw.maxAttempts === 'number'
      ? `Attempt ${raw.attempts}/${raw.maxAttempts}`
      : null;

  const mediaKey =
    typeof nestedRequest?.providerId === 'string' &&
    nestedRequest.providerId.trim() &&
    typeof nestedRequest?.externalId === 'string' &&
    nestedRequest.externalId.trim()
      ? `${nestedRequest.providerId.trim()}:${nestedRequest.externalId.trim()}`
      : null;

  return {
    id: String(raw.id),
    title,
    kind: raw.jobType,
    status: raw.status,
    ...(mediaKey ? { mediaKey } : {}),
    ...(typeof payload.progressPercent === 'number' ? { progress: payload.progressPercent } : {}),
    message: raw.lastError ?? attemptsMessage,
    createdAt: raw.createdAt ?? null,
    updatedAt: raw.updatedAt ?? null,
  };
}

function mapRequestStatus(raw: RawRequestStatus): ArrBaseMediaRequest {
  return {
    id: raw.remoteRequestId,
    title: raw.title?.trim() || raw.libraryExternalId || raw.remoteRequestId,
    source: raw.stage ?? null,
    workCode: raw.libraryExternalId ?? null,
    status: raw.status,
    progressPercent: typeof raw.progressPercent === 'number' ? raw.progressPercent : null,
    stage: raw.stage ?? null,
    message: raw.message ?? null,
    error: raw.error ?? null,
    updatedAt: raw.updatedAt ?? null,
  };
}

function mapReleaseCandidate(raw: RawReleaseCandidate): ArrBaseReleaseSearchResult {
  return {
    id: raw.guid,
    indexerId: raw.indexerId,
    title: raw.title,
    indexer: raw.indexerName ?? `Indexer #${raw.indexerId}`,
    protocol: raw.protocol,
    sizeBytes: raw.sizeBytes,
    seeders: raw.seeders ?? null,
    downloadUrl: raw.downloadUrl ?? null,
    infoUrl: raw.infoUrl ?? null,
  };
}

function mapExtensionRepo(raw: RawExtensionRepository): ArrExtensionRepo {
  return {
    id: raw.id,
    name: raw.name,
    indexUrl: raw.indexUrl,
    ...(typeof raw.ecosystem === 'string' ? { ecosystem: raw.ecosystem } : {}),
    enabled: raw.enabled,
    lastSyncedAt: raw.lastSyncedAt ?? null,
    createdAt: raw.createdAt ?? null,
    ...(typeof raw.synced === 'number' ? { synced: raw.synced } : {}),
    ...(typeof raw.syncError === 'string' ? { syncError: raw.syncError } : {}),
  };
}

function mapExtension(raw: RawInstalledExtension): ArrExtensionBundle {
  return {
    id: raw.id,
    repoId: raw.repoId,
    name: raw.name,
    version: raw.version,
    ...(typeof raw.ecosystem === 'string' ? { ecosystem: raw.ecosystem } : {}),
    description: null,
    sha256: raw.sha256,
    previousSha256: raw.approvedSha256 ?? null,
    ...(Array.isArray(raw.allowedHosts) ? { allowedHosts: raw.allowedHosts } : {}),
    ...(typeof raw.jpProxyPolicy === 'string' ? { jpProxyPolicy: raw.jpProxyPolicy } : {}),
    trustStatus: raw.status,
    bundleUrl: raw.downloadUrl,
    installed: Boolean(raw.installed),
    enabled: raw.status === 'approved',
    contentRating: raw.contentRating ?? null,
    ...(Array.isArray(raw.languages) ? { languages: raw.languages } : {}),
    apiFamily: raw.apiFamily ?? null,
    capabilities: raw.capabilities ?? [],
    settings: raw.settings ?? {},
    updatedAt: raw.updatedAt ?? null,
  };
}

export function buildCommonIntegrations(summary: RawSystemSummaryBase): ArrIntegrationSummary[] {
  return [
    {
      id: 'runner',
      name: 'Extension Runner',
      envVar: 'RUNNER_URL',
      configured: Boolean(summary.runnerUrl),
      enabled: Boolean(summary.runnerUrl && summary.runnerTokenConfigured),
      endpoint: summary.runnerUrl ?? null,
      note: summary.runnerUrl && !summary.runnerTokenConfigured ? 'RUNNER_TOKEN missing' : null,
    },
    {
      id: 'prowlarr',
      name: 'Prowlarr',
      envVar: 'PROWLARR_URL',
      configured: Boolean(summary.prowlarrUrl),
      enabled: Boolean(summary.prowlarrUrl && summary.prowlarrApiKeyConfigured),
      endpoint: summary.prowlarrUrl ?? null,
      note:
        summary.prowlarrUrl && !summary.prowlarrApiKeyConfigured
          ? 'PROWLARR_API_KEY missing'
          : null,
    },
    {
      id: 'sabnzbd',
      name: 'SABnzbd',
      envVar: 'SABNZBD_URL',
      configured: Boolean(summary.sabnzbdUrl),
      enabled: Boolean(summary.sabnzbdUrl && summary.sabnzbdApiKeyConfigured),
      endpoint: summary.sabnzbdUrl ?? null,
      note:
        summary.sabnzbdUrl && !summary.sabnzbdApiKeyConfigured
          ? 'SABNZBD_API_KEY missing'
          : null,
    },
    {
      id: 'qbittorrent',
      name: 'qBittorrent',
      envVar: 'QBITTORRENT_URL',
      configured: Boolean(summary.qbittorrentUrl),
      enabled: Boolean(
        summary.qbittorrentUrl &&
          summary.qbittorrentUsernameConfigured &&
          summary.qbittorrentPasswordConfigured,
      ),
      endpoint: summary.qbittorrentUrl ?? null,
      note:
        summary.qbittorrentUrl &&
        !(summary.qbittorrentUsernameConfigured && summary.qbittorrentPasswordConfigured)
          ? 'QBITTORRENT credentials missing'
          : null,
    },
    {
      id: 'uniseerr-webhook',
      name: 'UniSeerr Webhook',
      envVar: 'WEBHOOK_URL',
      configured: Boolean(summary.webhookUrl),
      enabled: Boolean(summary.webhookUrl && summary.webhookSecretConfigured),
      endpoint: summary.webhookUrl ?? null,
      note:
        summary.webhookUrl && !summary.webhookSecretConfigured ? 'WEBHOOK_SECRET missing' : null,
    },
  ];
}

export function createArrBaseApi() {
  return {
    async getAuthStatus(signal?: AbortSignal): Promise<ArrAuthStatus> {
      const raw = await arrRequestJson<RawAuthStatus>(
        '/api/v1/auth/status',
        withSignal(undefined, signal),
      );
      return {
        initialized: !raw.setupRequired,
        authenticated: Boolean(raw.authenticated),
        username: raw.username ?? null,
        authMode: raw.authMode ?? null,
        authKind: raw.authKind ?? null,
      };
    },

    async setup(credentials: ArrCredentialsInput, signal?: AbortSignal): Promise<ArrAuthStatus> {
      const raw = await arrRequestJson<RawAuthSession>(
        '/api/v1/auth/setup',
        withSignal(
          {
            method: 'POST',
            body: JSON.stringify(credentials),
          },
          signal,
        ),
      );
      return {
        initialized: true,
        authenticated: Boolean(raw.authenticated),
        username: raw.username ?? credentials.username,
      };
    },

    async login(credentials: ArrCredentialsInput, signal?: AbortSignal): Promise<ArrAuthStatus> {
      const raw = await arrRequestJson<RawAuthSession>(
        '/api/v1/auth/login',
        withSignal(
          {
            method: 'POST',
            body: JSON.stringify(credentials),
          },
          signal,
        ),
      );
      return {
        initialized: true,
        authenticated: Boolean(raw.authenticated),
        username: raw.username ?? credentials.username,
      };
    },

    async logout(signal?: AbortSignal): Promise<void> {
      await arrRequestJson<{ authenticated: boolean }>(
        '/api/v1/auth/logout',
        withSignal({ method: 'POST' }, signal),
      );
    },

    async getQueue(signal?: AbortSignal): Promise<ArrBaseQueueJob[]> {
      const payload = await arrRequestJson<{ items?: RawJobRecord[] }>(
        '/api/v1/queue',
        withSignal(undefined, signal),
      );
      return (payload.items ?? []).map(mapJobRecord);
    },

    async getRequests(signal?: AbortSignal): Promise<ArrBaseMediaRequest[]> {
      const payload = await arrRequestJson<{ items?: RawRequestStatus[] }>(
        '/api/v1/requests',
        withSignal(undefined, signal),
      );
      return (payload.items ?? []).map(mapRequestStatus);
    },

    async cancelRequest(requestId: string, signal?: AbortSignal): Promise<ArrBaseMediaRequest> {
      const raw = await arrRequestJson<RawRequestStatus>(
        `/api/v1/requests/${encodeURIComponent(requestId)}`,
        withSignal({ method: 'DELETE' }, signal),
      );
      return mapRequestStatus(raw);
    },

    async createRequest(
      input: ArrBaseCreateRequestInput,
      signal?: AbortSignal,
    ): Promise<ArrBaseMediaRequest> {
      const body: Record<string, unknown> = {
        externalId: input.externalId,
        title: input.title,
        requestedBy: input.requestedBy,
      };
      if (input.providerId) body.providerId = input.providerId;
      if (input.sourceUrl) body.sourceUrl = input.sourceUrl;
      if (typeof input.translate === 'boolean') body.translate = input.translate;
      if (input.releaseOverride) body.releaseOverride = input.releaseOverride;
      if (input.options) body.options = input.options;

      const raw = await arrRequestJson<RawRequestStatus>(
        '/api/v1/requests',
        withSignal(
          {
            method: 'POST',
            body: JSON.stringify(body),
          },
          signal,
        ),
      );
      return mapRequestStatus(raw);
    },

    async searchReleases(
      query: string,
      signal?: AbortSignal,
    ): Promise<ArrBaseReleaseSearchResult[]> {
      const params = new URLSearchParams({ query });
      const payload = await arrRequestJson<{ items?: RawReleaseCandidate[] }>(
        `/api/v1/releases/search?${params.toString()}`,
        withSignal(undefined, signal),
      );
      return (payload.items ?? []).map(mapReleaseCandidate);
    },

    async getExtensionRepos(signal?: AbortSignal): Promise<ArrExtensionRepo[]> {
      const payload = await arrRequestJson<{ items?: RawExtensionRepository[] }>(
        '/api/v1/extensions/repos',
        withSignal(undefined, signal),
      );
      return (payload.items ?? []).map(mapExtensionRepo);
    },

    async addExtensionRepo(
      input: {
        name?: string;
        indexUrl: string;
        ecosystem?: string;
      },
      signal?: AbortSignal,
    ): Promise<ArrExtensionRepo> {
      const body: Record<string, unknown> = {};
      if (typeof input.name === 'string' && input.name.trim()) {
        body.name = input.name.trim();
      }
      body.indexUrl = input.indexUrl;
      if (input.ecosystem) {
        body.ecosystem = input.ecosystem;
      }
      const raw = await arrRequestJson<RawExtensionRepository>(
        '/api/v1/extensions/repos',
        withSignal(
          {
            method: 'POST',
            body: JSON.stringify(body),
          },
          signal,
        ),
      );
      return mapExtensionRepo(raw);
    },

    async deleteExtensionRepo(repoId: string, signal?: AbortSignal): Promise<void> {
      await arrRequestJson<{ ok: boolean }>(
        `/api/v1/extensions/repos/${encodeURIComponent(repoId)}`,
        withSignal({ method: 'DELETE' }, signal),
      );
    },

    async syncExtensionRepo(repoId: string, signal?: AbortSignal): Promise<ArrExtensionBundle[]> {
      const payload = await arrRequestJson<{ items?: RawInstalledExtension[] }>(
        `/api/v1/extensions/repos/${encodeURIComponent(repoId)}/sync`,
        withSignal({ method: 'POST' }, signal),
      );
      return (payload.items ?? []).map(mapExtension);
    },

    async getExtensions(signal?: AbortSignal): Promise<ArrExtensionBundle[]> {
      const payload = await arrRequestJson<{ items?: RawInstalledExtension[] }>(
        '/api/v1/extensions',
        withSignal(undefined, signal),
      );
      return (payload.items ?? []).map(mapExtension);
    },

    async installExtension(
      extensionId: string,
      signal?: AbortSignal,
    ): Promise<ArrExtensionBundle> {
      const raw = await arrRequestJson<RawInstalledExtension>(
        `/api/v1/extensions/${encodeURIComponent(extensionId)}/install`,
        withSignal({ method: 'POST' }, signal),
      );
      return mapExtension(raw);
    },

    async approveExtension(
      extensionId: string,
      expectedSha256: string,
      signal?: AbortSignal,
    ): Promise<ArrExtensionBundle> {
      const raw = await arrRequestJson<RawInstalledExtension>(
        `/api/v1/extensions/${encodeURIComponent(extensionId)}/approve`,
        withSignal(
          {
            method: 'POST',
            body: JSON.stringify({ expectedSha256 }),
          },
          signal,
        ),
      );
      return mapExtension(raw);
    },

    async disableExtension(
      extensionId: string,
      signal?: AbortSignal,
    ): Promise<ArrExtensionBundle> {
      const raw = await arrRequestJson<RawInstalledExtension>(
        `/api/v1/extensions/${encodeURIComponent(extensionId)}/disable`,
        withSignal({ method: 'POST' }, signal),
      );
      return mapExtension(raw);
    },

    async updateExtensionSettings(
      extensionId: string,
      settings: Record<string, unknown>,
      signal?: AbortSignal,
    ): Promise<ArrExtensionBundle> {
      const raw = await arrRequestJson<RawInstalledExtension>(
        `/api/v1/extensions/${encodeURIComponent(extensionId)}/settings`,
        withSignal(
          {
            method: 'PUT',
            body: JSON.stringify(settings),
          },
          signal,
        ),
      );
      return mapExtension(raw);
    },

    async getSystemSummary<TSummary extends RawSystemSummaryBase = RawSystemSummaryBase>(
      signal?: AbortSignal,
    ): Promise<TSummary> {
      return arrRequestJson<TSummary>('/api/v1/system/summary', withSignal(undefined, signal));
    },

    async getRawSettings(signal?: AbortSignal): Promise<Record<string, string>> {
      const response = await arrRequestJson<RawSettingsResponse>(
        '/api/v1/settings',
        withSignal(undefined, signal),
      );
      return response.settings ?? {};
    },

    async updateRawSettings(
      settings: Record<string, string>,
      signal?: AbortSignal,
    ): Promise<Record<string, string>> {
      const response = await arrRequestJson<RawSettingsResponse>(
        '/api/v1/settings',
        withSignal(
          {
            method: 'PUT',
            body: JSON.stringify({ settings }),
          },
          signal,
        ),
      );
      return response.settings ?? {};
    },
  };
}
