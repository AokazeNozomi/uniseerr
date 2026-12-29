import { apiFetch } from './client';
import type { AuthStatus, CreatedApiKey, PersonalApiKey } from './types';

export function getAuthStatus(signal?: AbortSignal): Promise<AuthStatus> {
  return apiFetch<AuthStatus>('/api/v1/auth/status', { signal });
}

export function setupAdmin(input: {
  username: string;
  email?: string;
  password: string;
}): Promise<unknown> {
  return apiFetch('/api/v1/auth/setup', {
    method: 'POST',
    body: JSON.stringify(input),
  });
}

export function loginLocal(input: { username: string; password: string }): Promise<unknown> {
  return apiFetch('/api/v1/auth/login', {
    method: 'POST',
    body: JSON.stringify(input),
  });
}

export function logoutLocal(): Promise<void> {
  return apiFetch<void>('/api/v1/auth/logout', { method: 'POST' });
}

export function listPersonalApiKeys(
  signal?: AbortSignal,
): Promise<{ items: PersonalApiKey[] }> {
  return apiFetch<{ items: PersonalApiKey[] }>('/api/v1/users/me/api-keys', { signal });
}

export function createPersonalApiKey(name: string): Promise<CreatedApiKey> {
  return apiFetch<CreatedApiKey>('/api/v1/users/me/api-keys', {
    method: 'POST',
    body: JSON.stringify({ name }),
  });
}

export function revokePersonalApiKey(id: string): Promise<void> {
  return apiFetch<void>(`/api/v1/users/me/api-keys/${encodeURIComponent(id)}`, {
    method: 'DELETE',
  });
}
