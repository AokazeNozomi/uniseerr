import type {
  ActionResult,
  AuthStatus,
  CredentialsInput,
  ExtensionBundle,
  ExtensionRepo,
  ExtensionTrustStatus,
  ExtraItem,
  ExtraKind,
  IntegrationSummary,
  KeigoSubStatus,
  LibraryWork,
  LrcMode,
  MediaRequest,
  PhonarrSettings,
  QueueJob,
  ReleaseSearchResult,
  UpdateSettingsInput,
  WorkExtrasResponse,
} from './types';

export class ApiError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
  }
}

export function isSafeHttpOrRelativeUrl(raw: string | null | undefined): raw is string {
  if (!raw) return false;
  const trimmed = raw.trim();
  if (trimmed.startsWith('/') && !trimmed.startsWith('//')) {
    return true;
  }
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === 'https:' || parsed.protocol === 'http:';
  } catch {
    return false;
  }
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  const exponent = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  const value = bytes / 1024 ** exponent;
  return `${value >= 10 || exponent === 0 ? value.toFixed(0) : value.toFixed(1)} ${units[exponent]}`;
}

export function formatShortSha(sha256: string): string {
  if (sha256.length <= 16) return sha256;
  return `${sha256.slice(0, 10)}…${sha256.slice(-6)}`;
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

interface RawLibraryItem {
  externalId: string;
  providerId: string;
  canonicalIds?: Record<string, string>;
  title: string;
  subtitle?: string;
  isAdult?: boolean;
  mediaServerHint?: string;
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
  enabled: boolean;
  lastSyncedAt?: string;
  createdAt?: string;
}

interface RawInstalledExtension {
  id: string;
  repoId: string;
  name: string;
  version: string;
  downloadUrl: string;
  sha256: string;
  approvedSha256?: string;
  status: ExtensionTrustStatus;
  allowedHosts?: string[];
  jpProxyPolicy: string;
  contentRating?: string;
  capabilities?: string[];
  settings?: Record<string, unknown>;
  installed?: boolean;
  updatedAt?: string;
}

interface RawSystemSummary {
  configDir?: string;
  dataDir?: string;
  asmrDir?: string;
  doujinshiDir?: string;
  authMode?: string;
  runnerUrl?: string | null;
  runnerTokenConfigured?: boolean;
  jellyfinUrl?: string | null;
  jellyfinApiKeyConfigured?: boolean;
  keigosubUrl?: string | null;
  keigosubApiKeyConfigured?: boolean;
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

interface RawSettingsResponse {
  settings?: Record<string, string>;
}

function normalizeLrcMode(raw: unknown): LrcMode {
  if (typeof raw !== 'string') return 'none';
  const normalized = raw.trim().toLowerCase();
  if (normalized === 'bilingual') return 'bilingual';
  if (normalized === 'en-only' || normalized === 'en') return 'en-only';
  if (normalized === 'ja') return 'ja';
  return 'none';
}

function normalizeKeigoSubStatus(raw: unknown): KeigoSubStatus {
  if (typeof raw !== 'string') return 'none';
  const normalized = raw.trim().toLowerCase();
  switch (normalized) {
    case 'queued':
    case 'processing':
    case 'ready':
    case 'error':
    case 'unavailable':
    case 'none':
      return normalized;
    default:
      return 'none';
  }
}

function mapLibraryItem(raw: RawLibraryItem): LibraryWork {
  const cap = raw.capabilitiesState ?? {};
  const tags = Array.isArray(cap.tags)
    ? cap.tags.filter((tag): tag is string => typeof tag === 'string')
    : [];
  return {
    id: raw.externalId,
    title: raw.title,
    circle: raw.subtitle ?? null,
    workCode: raw.canonicalIds?.workCode ?? raw.canonicalIds?.rj ?? null,
    trackCount: typeof cap.trackCount === 'number' ? cap.trackCount : 0,
    hasScripts: Boolean(cap.hasScripts),
    extrasCount: typeof cap.extrasCount === 'number' ? cap.extrasCount : 0,
    format: typeof cap.format === 'string' ? cap.format : null,
    coverUrl: null,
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
  if (contentType === 'application/pdf' || entry.name.toLowerCase().endsWith('.pdf')) {
    return 'pdf';
  }
  if (contentType.startsWith('text/')) {
    return 'text';
  }
  return 'other';
}

function mapExtraEntry(workId: string, entry: RawExtraFileEntry): ExtraItem {
  const fileUrl = `/api/v1/library/${encodeURIComponent(workId)}/extras/${encodeRelativePath(entry.relativePath)}`;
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

function mapJobRecord(raw: RawJobRecord): QueueJob {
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

  return {
    id: String(raw.id),
    title,
    kind: raw.jobType,
    status: raw.status,
    progress: typeof payload.progressPercent === 'number' ? payload.progressPercent : null,
    message: raw.lastError ?? attemptsMessage,
    createdAt: raw.createdAt ?? null,
    updatedAt: raw.updatedAt ?? null,
  };
}

function mapRequestStatus(raw: RawRequestStatus): MediaRequest {
  return {
    id: raw.remoteRequestId,
    title: raw.libraryExternalId ?? raw.remoteRequestId,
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

function mapReleaseCandidate(raw: RawReleaseCandidate): ReleaseSearchResult {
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

function mapExtensionRepo(raw: RawExtensionRepository): ExtensionRepo {
  return {
    id: raw.id,
    name: raw.name,
    indexUrl: raw.indexUrl,
    enabled: raw.enabled,
    lastSyncedAt: raw.lastSyncedAt ?? null,
    createdAt: raw.createdAt ?? null,
  };
}

function mapExtension(raw: RawInstalledExtension): ExtensionBundle {
  return {
    id: raw.id,
    repoId: raw.repoId,
    name: raw.name,
    version: raw.version,
    description: null,
    sha256: raw.sha256,
    previousSha256: raw.approvedSha256 ?? null,
    allowedHosts: raw.allowedHosts ?? [],
    jpProxyPolicy: raw.jpProxyPolicy,
    trustStatus: raw.status,
    bundleUrl: raw.downloadUrl,
    installed: Boolean(raw.installed),
    enabled: raw.status === 'approved',
    contentRating: raw.contentRating ?? null,
    capabilities: raw.capabilities ?? [],
    updatedAt: raw.updatedAt ?? null,
  };
}

function buildIntegrations(summary: RawSystemSummary): IntegrationSummary[] {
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
      note: summary.prowlarrUrl && !summary.prowlarrApiKeyConfigured ? 'PROWLARR_API_KEY missing' : null,
    },
    {
      id: 'sabnzbd',
      name: 'SABnzbd',
      envVar: 'SABNZBD_URL',
      configured: Boolean(summary.sabnzbdUrl),
      enabled: Boolean(summary.sabnzbdUrl && summary.sabnzbdApiKeyConfigured),
      endpoint: summary.sabnzbdUrl ?? null,
      note: summary.sabnzbdUrl && !summary.sabnzbdApiKeyConfigured ? 'SABNZBD_API_KEY missing' : null,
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
      id: 'jellyfin',
      name: 'Jellyfin',
      envVar: 'JELLYFIN_URL',
      configured: Boolean(summary.jellyfinUrl),
      enabled: Boolean(summary.jellyfinUrl && summary.jellyfinApiKeyConfigured),
      endpoint: summary.jellyfinUrl ?? null,
      note: summary.jellyfinUrl && !summary.jellyfinApiKeyConfigured ? 'JELLYFIN_API_KEY missing' : null,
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
    {
      id: 'uniseerr-webhook',
      name: 'UniSeerr Webhook',
      envVar: 'WEBHOOK_URL',
      configured: Boolean(summary.webhookUrl),
      enabled: Boolean(summary.webhookUrl && summary.webhookSecretConfigured),
      endpoint: summary.webhookUrl ?? null,
      note: summary.webhookUrl && !summary.webhookSecretConfigured ? 'WEBHOOK_SECRET missing' : null,
    },
  ];
}

function parseBooleanSetting(raw: string | undefined, fallback: boolean): boolean {
  if (raw === undefined) return fallback;
  const normalized = raw.trim().toLowerCase();
  if (normalized === 'true' || normalized === '1') return true;
  if (normalized === 'false' || normalized === '0') return false;
  return fallback;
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
    runnerHealthy: null,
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

async function requestJson<T>(path: string, init: RequestInit = {}): Promise<T> {
  const method = (init.method ?? 'GET').toUpperCase();
  const isMutatingJson = method === 'POST' || method === 'PUT' || method === 'PATCH';
  const headers = new Headers(init.headers);
  headers.set('Accept', 'application/json');
  if (isMutatingJson || (init.body !== undefined && !headers.has('Content-Type'))) {
    headers.set('Content-Type', 'application/json');
  }

  const response = await fetch(path, {
    credentials: 'same-origin',
    ...init,
    ...(isMutatingJson ? { body: init.body ?? '{}' } : {}),
    headers,
  });

  if (!response.ok) {
    let message = `Request failed (${response.status})`;
    const rawText = await response.text().catch(() => '');
    if (rawText.trim()) {
      try {
        const data = JSON.parse(rawText) as {
          error?: string | { message?: string };
          message?: string;
          detail?: string;
        };
        if (typeof data.error === 'string') {
          message = data.error;
        } else if (data.error && typeof data.error === 'object' && typeof data.error.message === 'string') {
          message = data.error.message;
        } else {
          message = data.message ?? data.detail ?? message;
        }
      } catch {
        message = rawText.trim();
      }
    }
    throw new ApiError(response.status, message);
  }

  if (response.status === 204) {
    return undefined as T;
  }
  return (await response.json()) as T;
}

export const api = {
  async getAuthStatus(): Promise<AuthStatus> {
    const raw = await requestJson<RawAuthStatus>('/api/v1/auth/status');
    return {
      initialized: !raw.setupRequired,
      authenticated: Boolean(raw.authenticated),
      username: raw.username ?? null,
      authMode: raw.authMode ?? null,
      authKind: raw.authKind ?? null,
    };
  },

  async setup(credentials: CredentialsInput): Promise<AuthStatus> {
    const raw = await requestJson<RawAuthSession>('/api/v1/auth/setup', {
      method: 'POST',
      body: JSON.stringify(credentials),
    });
    return {
      initialized: true,
      authenticated: Boolean(raw.authenticated),
      username: raw.username ?? credentials.username,
    };
  },

  async login(credentials: CredentialsInput): Promise<AuthStatus> {
    const raw = await requestJson<RawAuthSession>('/api/v1/auth/login', {
      method: 'POST',
      body: JSON.stringify(credentials),
    });
    return {
      initialized: true,
      authenticated: Boolean(raw.authenticated),
      username: raw.username ?? credentials.username,
    };
  },

  async logout(): Promise<void> {
    await requestJson<{ authenticated: boolean }>('/api/v1/auth/logout', { method: 'POST' });
  },

  async getLibrary(): Promise<LibraryWork[]> {
    const payload = await requestJson<{ items?: RawLibraryItem[] }>('/api/v1/library');
    return (payload.items ?? []).map(mapLibraryItem);
  },

  async generateSubtitles(workId: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/actions/generate_subtitles`,
      { method: 'POST' },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      status: typeof raw.data?.status === 'string' ? raw.data.status : null,
      lrcMode: null,
    };
  },

  async setLrcMode(workId: string, lrcMode: 'en-only' | 'bilingual'): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/actions/set_lrc_mode`,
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

  async getWorkExtras(workId: string): Promise<WorkExtrasResponse> {
    const payload = await requestJson<{ items?: RawExtraFileEntry[] }>(
      `/api/v1/library/${encodeURIComponent(workId)}/extras`,
    );
    const items = (payload.items ?? []).map((entry) => mapExtraEntry(workId, entry));
    return {
      workId,
      items,
      cbzDownloadUrl: `/api/v1/library/${encodeURIComponent(workId)}/extras/export.cbz`,
      canSaveToDoujinshi: true,
    };
  },

  async exportExtrasCbz(workId: string): Promise<ActionResult> {
    const raw = await requestJson<RawActionResult>(
      `/api/v1/library/${encodeURIComponent(workId)}/actions/export_extras_cbz`,
      { method: 'POST' },
    );
    return {
      ok: raw.ok,
      message: raw.message ?? null,
      fileName: typeof raw.data?.fileName === 'string' ? raw.data.fileName : null,
    };
  },

  async getQueue(): Promise<QueueJob[]> {
    const payload = await requestJson<{ items?: RawJobRecord[] }>('/api/v1/queue');
    return (payload.items ?? []).map(mapJobRecord);
  },

  async getRequests(): Promise<MediaRequest[]> {
    const payload = await requestJson<{ items?: RawRequestStatus[] }>('/api/v1/requests');
    return (payload.items ?? []).map(mapRequestStatus);
  },

  async cancelRequest(requestId: string): Promise<MediaRequest> {
    const raw = await requestJson<RawRequestStatus>(
      `/api/v1/requests/${encodeURIComponent(requestId)}`,
      { method: 'DELETE' },
    );
    return mapRequestStatus(raw);
  },

  async createRequest(input: {
    externalId: string;
    title: string;
    requestedBy: string;
    providerId?: string;
    sourceUrl?: string | null;
    releaseOverride?: { guid: string; indexerId: number };
    options?: Record<string, unknown>;
  }): Promise<MediaRequest> {
    const body: Record<string, unknown> = {
      externalId: input.externalId,
      title: input.title,
      requestedBy: input.requestedBy,
    };
    if (input.providerId) body.providerId = input.providerId;
    if (input.sourceUrl) body.sourceUrl = input.sourceUrl;
    if (input.releaseOverride) body.releaseOverride = input.releaseOverride;
    if (input.options) body.options = input.options;

    const raw = await requestJson<RawRequestStatus>('/api/v1/requests', {
      method: 'POST',
      body: JSON.stringify(body),
    });
    return mapRequestStatus(raw);
  },

  async searchReleases(query: string): Promise<ReleaseSearchResult[]> {
    const params = new URLSearchParams({ query });
    const payload = await requestJson<{ items?: RawReleaseCandidate[] }>(
      `/api/v1/releases/search?${params.toString()}`,
    );
    return (payload.items ?? []).map(mapReleaseCandidate);
  },

  async getExtensionRepos(): Promise<ExtensionRepo[]> {
    const payload = await requestJson<{ items?: RawExtensionRepository[] }>(
      '/api/v1/extensions/repos',
    );
    return (payload.items ?? []).map(mapExtensionRepo);
  },

  async addExtensionRepo(input: { name: string; indexUrl: string }): Promise<ExtensionRepo> {
    const raw = await requestJson<RawExtensionRepository>('/api/v1/extensions/repos', {
      method: 'POST',
      body: JSON.stringify(input),
    });
    return mapExtensionRepo(raw);
  },

  async deleteExtensionRepo(repoId: string): Promise<void> {
    await requestJson<{ ok: boolean }>(
      `/api/v1/extensions/repos/${encodeURIComponent(repoId)}`,
      { method: 'DELETE' },
    );
  },

  async syncExtensionRepo(repoId: string): Promise<ExtensionBundle[]> {
    const payload = await requestJson<{ items?: RawInstalledExtension[] }>(
      `/api/v1/extensions/repos/${encodeURIComponent(repoId)}/sync`,
      { method: 'POST' },
    );
    return (payload.items ?? []).map(mapExtension);
  },

  async getExtensions(): Promise<ExtensionBundle[]> {
    const payload = await requestJson<{ items?: RawInstalledExtension[] }>('/api/v1/extensions');
    return (payload.items ?? []).map(mapExtension);
  },

  async installExtension(extensionId: string): Promise<ExtensionBundle> {
    const raw = await requestJson<RawInstalledExtension>(
      `/api/v1/extensions/${encodeURIComponent(extensionId)}/install`,
      { method: 'POST' },
    );
    return mapExtension(raw);
  },

  async approveExtension(extensionId: string, expectedSha256: string): Promise<ExtensionBundle> {
    const raw = await requestJson<RawInstalledExtension>(
      `/api/v1/extensions/${encodeURIComponent(extensionId)}/approve`,
      {
        method: 'POST',
        body: JSON.stringify({ expectedSha256 }),
      },
    );
    return mapExtension(raw);
  },

  async disableExtension(extensionId: string): Promise<ExtensionBundle> {
    const raw = await requestJson<RawInstalledExtension>(
      `/api/v1/extensions/${encodeURIComponent(extensionId)}/disable`,
      { method: 'POST' },
    );
    return mapExtension(raw);
  },

  async getSettings(): Promise<PhonarrSettings> {
    const [summary, settingsResponse] = await Promise.all([
      requestJson<RawSystemSummary>('/api/v1/system/summary'),
      requestJson<RawSettingsResponse>('/api/v1/settings'),
    ]);
    return mapSettings(summary, settingsResponse.settings ?? {});
  },

  async updateSettings(input: UpdateSettingsInput): Promise<PhonarrSettings> {
    const payload = await requestJson<RawSettingsResponse>('/api/v1/settings', {
      method: 'PUT',
      body: JSON.stringify({ settings: serializeSettingsInput(input) }),
    });
    const summary = await requestJson<RawSystemSummary>('/api/v1/system/summary');
    return mapSettings(summary, payload.settings ?? {});
  },
};
