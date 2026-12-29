import { apiFetch, apiRequest, throwApiError } from './client';
import type {
  ExtensionAuthLoginResponse,
  ExtensionAuthLogoutResponse,
  ExtensionRepoAddResponse,
  ExtensionRepoSyncResponse,
  ExtensionRestoreResponse,
  ExtensionSettingsResponse,
  ExtensionsListResponse,
  InstalledExtension,
} from './types';

export const REDACTED_SETTING_PLACEHOLDER = '[REDACTED]';

export function getExtensions(signal?: AbortSignal): Promise<ExtensionsListResponse> {
  return apiFetch<ExtensionsListResponse>('/api/v1/extensions', { signal });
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

export async function loginExtension(
  extensionId: string,
  credentials: Record<string, string>,
): Promise<ExtensionAuthLoginResponse> {
  const result = await apiRequest(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/auth/login`,
    {
      method: 'POST',
      body: JSON.stringify(credentials),
    },
  );
  if (result.status === 422 && typeof result.payload === 'object' && result.payload !== null) {
    const body = result.payload as { challenge?: unknown; message?: unknown };
    return {
      ok: false,
      challenge: body.challenge === true,
      message:
        typeof body.message === 'string' && body.message.trim().length > 0
          ? body.message
          : 'Sign-in failed.',
    };
  }
  if (!result.ok) {
    throwApiError(result.payload, result.status);
  }
  return result.payload as ExtensionAuthLoginResponse;
}

export function logoutExtension(extensionId: string): Promise<ExtensionAuthLogoutResponse> {
  return apiFetch<ExtensionAuthLogoutResponse>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/auth/logout`,
    {
      method: 'POST',
    },
  );
}

export function getExtensionSettings(
  extensionId: string,
  signal?: AbortSignal,
): Promise<ExtensionSettingsResponse> {
  return apiFetch<ExtensionSettingsResponse>(
    `/api/v1/extensions/${encodeURIComponent(extensionId)}/settings`,
    { signal },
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
