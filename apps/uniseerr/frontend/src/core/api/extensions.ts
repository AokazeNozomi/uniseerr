import { apiFetch } from './client';
import type {
  CatalogBrowseResponse,
  DiscoverFilter,
  DiscoverProvidersResponse,
  DiscoverResponse,
  ExtensionRepo,
  ExtensionRepoSyncResponse,
  ExtensionRestoreResponse,
  ExtensionSettingsResponse,
  ExtensionsListResponse,
  InstalledExtension,
  LibraryResponse,
  LibrarySort,
  MediaDomain,
  SearchResponse,
} from './types';

export const REDACTED_SETTING_PLACEHOLDER = '[REDACTED]';

export function getDiscoverProviders(signal?: AbortSignal): Promise<DiscoverProvidersResponse> {
  return apiFetch<DiscoverProvidersResponse>('/api/v1/discover/providers', { signal });
}

export function getDiscover({
  mediaType = 'all',
  page = 1,
  railOffset = 0,
  railLimit = 6,
}: {
  mediaType?: DiscoverFilter;
  page?: number;
  railOffset?: number;
  railLimit?: number;
}): Promise<DiscoverResponse> {
  const params = new URLSearchParams({
    mediaType,
    page: String(page),
    railOffset: String(railOffset),
    railLimit: String(railLimit),
  });
  return apiFetch<DiscoverResponse>(`/api/v1/discover?${params.toString()}`);
}

export function browseCatalog({
  mediaType,
  providerId,
  rail,
  query,
  page = 1,
  limit = 24,
}: {
  mediaType?: DiscoverFilter;
  providerId?: string;
  rail?: string;
  query?: string;
  page?: number;
  limit?: number;
}): Promise<CatalogBrowseResponse> {
  const params = new URLSearchParams({
    page: String(page),
    limit: String(limit),
  });
  if (mediaType && mediaType !== 'all') {
    params.set('mediaType', mediaType);
  }
  if (providerId) {
    params.set('providerId', providerId);
  }
  if (rail) {
    params.set('rail', rail);
  }
  if (query) {
    params.set('query', query);
  }
  return apiFetch<CatalogBrowseResponse>(`/api/v1/catalog/browse?${params.toString()}`);
}

export function searchCatalog({
  query,
  mediaType,
  providerId,
  page = 1,
}: {
  query: string;
  mediaType?: DiscoverFilter;
  providerId?: string;
  page?: number;
}): Promise<SearchResponse> {
  const params = new URLSearchParams({
    query: query.trim(),
    page: String(page),
  });
  if (mediaType && mediaType !== 'all') {
    params.set('mediaType', mediaType);
  }
  if (providerId) {
    params.set('providerId', providerId);
  }
  return apiFetch<SearchResponse>(`/api/v1/search?${params.toString()}`);
}

export function getLibrary({
  mediaType,
  instanceId,
  q,
  sort = 'recent',
  limit,
  offset,
}: {
  mediaType?: MediaDomain;
  instanceId?: string;
  q?: string;
  sort?: LibrarySort;
  limit?: number;
  offset?: number;
} = {}): Promise<LibraryResponse> {
  const params = new URLSearchParams();
  if (mediaType) {
    params.set('mediaType', mediaType);
  }
  if (instanceId) {
    params.set('instanceId', instanceId);
  }
  if (q && q.trim()) {
    params.set('q', q.trim());
  }
  if (sort) {
    params.set('sort', sort);
  }
  if (typeof limit === 'number') {
    params.set('limit', String(limit));
  }
  if (typeof offset === 'number') {
    params.set('offset', String(offset));
  }
  const suffix = params.toString();
  return apiFetch<LibraryResponse>(`/api/v1/library${suffix ? `?${suffix}` : ''}`);
}

export function getExtensions(): Promise<ExtensionsListResponse> {
  return apiFetch<ExtensionsListResponse>('/api/v1/extensions');
}

export function getExtensionRepos(): Promise<{ items: ExtensionRepo[] }> {
  return apiFetch<{ items: ExtensionRepo[] }>('/api/v1/extensions/repos');
}

export function addExtensionRepo(input: {
  name: string;
  url: string;
  enabled?: boolean;
  id?: string;
}): Promise<ExtensionRepo> {
  return apiFetch<ExtensionRepo>('/api/v1/extensions/repos', {
    method: 'POST',
    body: JSON.stringify(input),
  });
}

export function syncExtensionRepo(repoId: string): Promise<ExtensionRepoSyncResponse> {
  return apiFetch<ExtensionRepoSyncResponse>(
    `/api/v1/extensions/repos/${encodeURIComponent(repoId)}/sync`,
    { method: 'POST' },
  );
}

export function deleteExtensionRepo(repoId: string): Promise<void> {
  return apiFetch<void>(`/api/v1/extensions/repos/${encodeURIComponent(repoId)}`, {
    method: 'DELETE',
  });
}

export function installExtension(input: {
  repoId?: string;
  extensionId: string;
}): Promise<InstalledExtension> {
  return apiFetch<InstalledExtension>('/api/v1/extensions/install', {
    method: 'POST',
    body: JSON.stringify(input),
  });
}

export function approveExtension(
  extensionId: string,
  expectedSha256: string,
): Promise<InstalledExtension> {
  return apiFetch<InstalledExtension>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/approve`,
    {
      method: 'POST',
      body: JSON.stringify({ expectedSha256 }),
    },
  );
}

export function updateExtensionFlags(
  extensionId: string,
  patch: { enabled?: boolean; showInDiscover?: boolean },
): Promise<InstalledExtension> {
  return apiFetch<InstalledExtension>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}`,
    {
      method: 'PATCH',
      body: JSON.stringify(patch),
    },
  );
}

export function getExtensionSettings(extensionId: string): Promise<ExtensionSettingsResponse> {
  return apiFetch<ExtensionSettingsResponse>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/settings`,
  );
}

export function updateExtensionSettings(
  extensionId: string,
  settings: Record<string, unknown>,
): Promise<ExtensionSettingsResponse> {
  return apiFetch<ExtensionSettingsResponse>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/settings`,
    {
      method: 'PUT',
      body: JSON.stringify({ settings }),
    },
  );
}

export function removeExtension(extensionId: string): Promise<void> {
  return apiFetch<void>(`/api/v1/extensions/${encodeURIComponent(extensionId)}`, {
    method: 'DELETE',
  });
}

export function restoreBuiltinExtensions(): Promise<ExtensionRestoreResponse> {
  return apiFetch<ExtensionRestoreResponse>('/api/v1/extensions/restore-builtins', {
    method: 'POST',
  });
}
