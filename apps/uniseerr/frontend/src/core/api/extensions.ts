import { ApiError, apiFetch } from './client';
import type {
  CatalogBrowseResponse,
  DiscoverFilter,
  DiscoverProvidersResponse,
  DiscoverResponse,
  ExtensionAuthLoginResponse,
  ExtensionAuthLogoutResponse,
  ExtensionRepo,
  ExtensionRepoAddResponse,
  ExtensionRepoSyncResponse,
  ExtensionRestoreResponse,
  ExtensionSettingsResponse,
  ExtensionsListResponse,
  InstalledExtension,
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

export function getExtensions(): Promise<ExtensionsListResponse> {
  return apiFetch<ExtensionsListResponse>('/api/v1/extensions');
}

export function getExtensionRepos(): Promise<{ items: ExtensionRepo[] }> {
  return apiFetch<{ items: ExtensionRepo[] }>('/api/v1/extensions/repos');
}

export function addExtensionRepo(input: {
  name?: string;
  url: string;
  enabled?: boolean;
  id?: string;
}): Promise<ExtensionRepoAddResponse> {
  const payload: {
    name?: string;
    url: string;
    enabled?: boolean;
    id?: string;
  } = { url: input.url };
  const trimmedName = input.name?.trim();
  if (trimmedName) {
    payload.name = trimmedName;
  }
  if (input.enabled !== undefined) {
    payload.enabled = input.enabled;
  }
  if (input.id !== undefined) {
    payload.id = input.id;
  }
  return apiFetch<ExtensionRepoAddResponse>('/api/v1/extensions/repos', {
    method: 'POST',
    body: JSON.stringify(payload),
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

export function updateExtension(
  extensionId: string,
  patch: { enabled?: boolean; showInDiscover?: boolean; useProxy?: boolean | null },
): Promise<InstalledExtension> {
  return apiFetch<InstalledExtension>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}`,
    {
      method: 'PATCH',
      body: JSON.stringify(patch),
    },
  );
}

export const updateExtensionFlags = updateExtension;

export async function loginExtension(
  extensionId: string,
  credentials: Record<string, string>,
): Promise<ExtensionAuthLoginResponse> {
  const response = await fetch(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/auth/login`,
    {
      credentials: 'same-origin',
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(credentials),
    },
  );
  const text = await response.text();
  let payload: unknown = {};
  if (text.length > 0) {
    try {
      payload = JSON.parse(text);
    } catch {
      payload = {};
    }
  }
  if (response.status === 401) {
    window.dispatchEvent(new CustomEvent('uniseerr:unauthorized'));
  }
  if (response.status === 422 && typeof payload === 'object' && payload !== null) {
    const body = payload as { ok?: unknown; challenge?: unknown; message?: unknown };
    return {
      ok: false,
      challenge: body.challenge === true,
      message:
        typeof body.message === 'string' && body.message.trim().length > 0
          ? body.message
          : 'Sign-in failed.',
    };
  }
  if (!response.ok) {
    const errorObject =
      typeof payload === 'object' && payload !== null && 'error' in payload
        ? (payload as { error?: { code?: unknown; message?: unknown } }).error
        : undefined;
    const message =
      typeof errorObject?.message === 'string' && errorObject.message.length > 0
        ? errorObject.message
        : `Request failed (HTTP ${response.status})`;
    const code =
      typeof errorObject?.code === 'string' && errorObject.code.length > 0
        ? errorObject.code
        : 'http_error';
    throw new ApiError(message, response.status, code);
  }
  return payload as ExtensionAuthLoginResponse;
}

export function logoutExtension(extensionId: string): Promise<ExtensionAuthLogoutResponse> {
  return apiFetch<ExtensionAuthLogoutResponse>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/auth/logout`,
    {
      method: 'POST',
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
