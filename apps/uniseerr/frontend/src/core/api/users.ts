import { apiFetch } from './client';
import type { UserProfile } from './types';

export function listUsers(signal?: AbortSignal): Promise<{ items: UserProfile[] }> {
  return apiFetch<{ items: UserProfile[] }>('/api/v1/users', { signal });
}

export function updateUser(id: string, patch: Partial<UserProfile>): Promise<UserProfile> {
  return apiFetch<UserProfile>(`/api/v1/users/${encodeURIComponent(id)}`, {
    method: 'PATCH',
    body: JSON.stringify(patch),
  });
}
