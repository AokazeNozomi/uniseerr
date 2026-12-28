export type MediaDomain = 'movie' | 'tv' | 'anime' | 'manga' | 'audio';
export type DiscoverFilter = 'all' | MediaDomain;
export type AuthMode = 'local' | 'oidc' | 'external';
export type UserRole = 'admin' | 'user';

export type AvailabilityStatus = 'available' | 'requested' | 'pending' | 'none';

export type RequestStatus =
  | 'pending'
  | 'approved'
  | 'queued'
  | 'downloading'
  | 'processing'
  | 'available'
  | 'declined'
  | 'cancelled'
  | 'failed';

export const TERMINAL_REQUEST_STATUSES: ReadonlySet<RequestStatus> = new Set([
  'cancelled',
  'available',
  'declined',
  'failed',
]);

export type ServiceInstanceKind =
  | 'radarr'
  | 'sonarr'
  | 'whisparr'
  | 'scryer'
  | 'inkarr'
  | 'phonarr'
  | 'jellyfin'
  | 'komga'
  | 'shoko';

export interface UserProfile {
  id: string;
  username: string;
  displayName?: string;
  email?: string;
  role: UserRole;
  allowAdult: boolean;
  autoApprove: boolean;
  quotaLimit: number;
  quotaUsed?: number;
  enabled: boolean;
  createdAt?: string;
}

export interface AuthStatus {
  initialized: boolean;
  authMode: AuthMode;
  authenticated: boolean;
  oidcEnabled: boolean;
  oidcProviderName?: string;
  oidcAutoLogin?: boolean;
  allowLocalFallback?: boolean;
  user: UserProfile | null;
  effectiveAllowAdult: boolean;
}

export interface MediaServerLink {
  label: string;
  service: string;
  url: string;
}

export interface ReleaseOption {
  id: string;
  title: string;
  format?: string;
  sizeLabel?: string;
  indexer?: string;
  instanceId?: string;
  instanceName?: string;
}

export interface MediaItem {
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  title: string;
  subtitle?: string;
  year?: number;
  coverUrl?: string;
  overview?: string;
  rating?: number;
  isAdult?: boolean;
  availabilityStatus?: AvailabilityStatus;
  tags?: string[];
  supportsReleasePicker?: boolean;
  mediaServerLinks?: MediaServerLink[];
}

export interface FailedProvider {
  id: string;
  message: string;
}

export interface DiscoverProviderRail {
  id: string;
  label: string;
  description?: string;
  mediaType?: MediaDomain;
  sort?: string;
  adultOnly: boolean;
}

export interface DiscoverProvider {
  id: string;
  name: string;
  media: MediaDomain[];
  contentRating: ExtensionContentRating;
  languages: string[];
  rails: DiscoverProviderRail[];
  showInDiscover: boolean;
  isBuiltin: boolean;
}

export interface DiscoverProvidersResponse {
  items: DiscoverProvider[];
}

export interface DiscoverRail {
  id: string;
  title: string;
  providerId?: string;
  mediaType?: MediaDomain;
  items: MediaItem[];
}

export interface DiscoverResponse {
  rails: DiscoverRail[];
  items?: MediaItem[];
  failedProviders?: FailedProvider[];
  providerCounts?: Record<string, number>;
  totalRails?: number;
  hasMoreRails?: boolean;
}

export interface CatalogBrowseResponse {
  items: MediaItem[];
  failedProviders?: FailedProvider[];
}

export interface SearchResponse {
  items: MediaItem[];
  total?: number;
  failedProviders?: FailedProvider[];
  providerCounts?: Record<string, number>;
}

export interface MediaDetail extends MediaItem {
  creator?: string;
  genres?: string[];
  pageCount?: number;
  durationMinutes?: number;
  playbackUrl?: string;
}

export type LibrarySort = 'recent' | 'title_asc' | 'title_desc';

export interface LibraryResponse {
  items: LibraryItem[];
  total: number;
  limit: number;
  offset: number;
  hasMore: boolean;
}

export type ExtensionStatus = 'approved' | 'pending_approval' | 'disabled';
export type ExtensionContentRating = 'safe' | 'mixed' | 'adult';

export interface ExtensionSettingFieldSchema {
  key: string;
  label: string;
  type: 'string' | 'text' | 'number' | 'boolean' | 'select' | string;
  secret?: boolean;
  required?: boolean;
  description?: string;
  defaultValue?: unknown;
  options?: string[];
}

export interface RedactedSettingField {
  key: string;
  label: string;
  type: string;
  secret: boolean;
  required: boolean;
  description?: string;
  defaultValue?: unknown;
  options?: string[];
  hasValue: boolean;
  usesEnvFallback: boolean;
  value?: unknown;
}

export interface InstalledExtension {
  id: string;
  name: string;
  version: string;
  description: string;
  sourceRepoId?: string;
  sourceUrl?: string;
  expectedSha256: string;
  approvedSha256?: string;
  trustedAt?: string;
  status: ExtensionStatus;
  isBuiltin: boolean;
  isApproved: boolean;
  enabled: boolean;
  showInDiscover: boolean;
  configured: boolean;
  contentRating: ExtensionContentRating;
  languages: string[];
  media: string[];
  hosts: string[];
  covers: string[];
  rails: DiscoverProviderRail[];
  settingsSchema: ExtensionSettingFieldSchema[];
  settings: RedactedSettingField[];
  lastError?: string;
  installedAt: string;
  updatedAt: string;
}

export interface AvailableRepoEntry {
  repoId: string;
  repoName?: string;
  id: string;
  name: string;
  version: string;
  description: string;
  scriptUrl: string;
  sha256: string;
  contentRating: ExtensionContentRating;
  languages: string[];
  media: string[];
  hosts: string[];
  covers: string[];
  installed: boolean;
  installedVersion?: string;
  updateAvailable: boolean;
  updatedAt: string;
}

export interface ExtensionRepo {
  id: string;
  name: string;
  url: string;
  enabled: boolean;
  lastSyncedAt?: string;
  lastError?: string;
  entryCount: number;
  createdAt: string;
  updatedAt: string;
}

export interface ExtensionsListResponse {
  items: InstalledExtension[];
  available: AvailableRepoEntry[];
  repos: ExtensionRepo[];
}

export interface ExtensionRepoSyncResponse {
  repo: ExtensionRepo;
  synced: number;
}

export interface ExtensionSettingsResponse {
  extensionId: string;
  fields: RedactedSettingField[];
}

export interface ExtensionRestoreResponse {
  restored: string[];
  items: InstalledExtension[];
}

export interface MediaRequest {
  id: string;
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  title: string;
  coverUrl?: string;
  status: RequestStatus;
  progress?: number;
  isAdult?: boolean;
  requestedBy?: string;
  requestedByUsername?: string;
  releaseTitle?: string;
  targetInstanceName?: string;
  note?: string;
  createdAt: string;
  updatedAt?: string;
}

export interface LibraryCapabilities {
  hydrate?: boolean;
  generateSubtitles?: boolean;
  lrcToggle?: boolean;
  extrasGallery?: boolean;
}

export interface LibraryItem {
  id: string;
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  title: string;
  coverUrl?: string;
  isAdult?: boolean;
  sourceInstanceName?: string;
  lrcMode?: 'en-only' | 'bilingual';
  capabilities?: LibraryCapabilities;
  mediaServerLinks?: MediaServerLink[];
  addedAt?: string;
}

export interface ExtraAsset {
  id: string;
  title: string;
  kind: string;
  url: string;
  mimeType?: string;
  sizeBytes?: number;
}

export interface WatchRule {
  id: string;
  name: string;
  mediaType: MediaDomain;
  providerId: string;
  query: string;
  maxPages: number;
  isAdult: boolean;
  autoRequest: boolean;
  enabled: boolean;
  autoPaused: boolean;
  autoPauseReason?: string;
  lastRunAt?: string;
}

export interface PersonalApiKey {
  id: string;
  name: string;
  prefix: string;
  createdAt: string;
  lastUsedAt?: string;
}

export interface CreatedApiKey extends PersonalApiKey {
  key: string;
}

export interface AppSettings {
  allowAdultContent: boolean;
  enabledDomains: MediaDomain[];
  defaultQuota: number;
  sfwWebhookUrlSet: boolean;
  adultWebhookUrlSet: boolean;
  webhookSecretSet: boolean;
}

export interface ServiceInstance {
  id: string;
  name: string;
  kind: ServiceInstanceKind;
  baseUrl: string;
  publicUrl?: string;
  enabled: boolean;
  isDefault: boolean;
  isAdult?: boolean;
  apiKeySet: boolean;
  webhookSecretSet: boolean;
  lastTestStatus?: 'ok' | 'error';
  lastTestMessage?: string;
  lastTestedAt?: string;
}

export interface ServiceInstanceInput {
  name: string;
  kind: ServiceInstanceKind;
  baseUrl: string;
  publicUrl?: string | null;
  apiKey?: string;
  webhookSecret?: string;
  enabled?: boolean;
  isDefault?: boolean;
  isAdult?: boolean;
}

export interface ServiceInstanceUpdateInput {
  name?: string;
  baseUrl?: string;
  publicUrl?: string | null;
  clearPublicUrl?: boolean;
  apiKey?: string;
  clearApiKey?: boolean;
  webhookSecret?: string;
  clearWebhookSecret?: boolean;
  enabled?: boolean;
  isDefault?: boolean;
  isAdult?: boolean;
}

export interface InstanceTestResult {
  ok: boolean;
  message: string;
  latencyMs?: number;
  version?: string;
}

export const MEDIA_DOMAINS: readonly { value: MediaDomain; label: string }[] = [
  { value: 'movie', label: 'Movies' },
  { value: 'tv', label: 'TV' },
  { value: 'anime', label: 'Anime' },
  { value: 'manga', label: 'Manga' },
  { value: 'audio', label: 'Audio' },
];

export const DISCOVER_FILTERS: readonly { value: DiscoverFilter; label: string }[] = [
  { value: 'all', label: 'All' },
  ...MEDIA_DOMAINS,
];

export const SERVICE_INSTANCE_KINDS: readonly {
  value: ServiceInstanceKind;
  label: string;
  group: string;
}[] = [
  { value: 'radarr', label: 'Radarr', group: 'Movies' },
  { value: 'sonarr', label: 'Sonarr', group: 'TV & Anime' },
  { value: 'whisparr', label: 'Whisparr', group: 'TV & Video' },
  { value: 'scryer', label: 'Scryer', group: 'Anime' },
  { value: 'inkarr', label: 'Inkarr', group: 'Manga / Comics' },
  { value: 'phonarr', label: 'Phonarr', group: 'Audio / Voiceworks' },
  { value: 'jellyfin', label: 'Jellyfin', group: 'Media Server' },
  { value: 'komga', label: 'Komga', group: 'Media Server' },
  { value: 'shoko', label: 'Shoko', group: 'Media Server' },
];

export function mediaDomainLabel(domain: MediaDomain): string {
  switch (domain) {
    case 'movie':
      return 'Movie';
    case 'tv':
      return 'TV';
    case 'anime':
      return 'Anime';
    case 'manga':
      return 'Manga';
    case 'audio':
      return 'Audio';
  }
}

export function mediaItemKey(item: Pick<MediaItem, 'mediaType' | 'providerId' | 'externalId'>): string {
  return `${item.mediaType}:${item.providerId}:${item.externalId}`;
}

export function safeExternalUrl(url: string | undefined): string | null {
  if (!url) {
    return null;
  }
  try {
    const parsed = new URL(url, window.location.origin);
    if (parsed.protocol === 'http:' || parsed.protocol === 'https:') {
      return parsed.href;
    }
  } catch {
    return null;
  }
  return null;
}

export function rawRailIdForProvider(rail: Pick<DiscoverRail, 'id' | 'providerId'>): string {
  if (rail.providerId && rail.id.startsWith(`${rail.providerId}:`)) {
    return rail.id.slice(rail.providerId.length + 1);
  }
  return rail.id;
}

export function safeCoverUrl(item: Pick<MediaItem, 'coverUrl' | 'mediaType' | 'providerId' | 'externalId'>): string {
  if (item.coverUrl && item.coverUrl.startsWith('/api/v1/covers/')) {
    return item.coverUrl;
  }
  return `/api/v1/covers/${encodeURIComponent(item.mediaType)}/${encodeURIComponent(item.providerId)}/${encodeURIComponent(item.externalId)}`;
}
