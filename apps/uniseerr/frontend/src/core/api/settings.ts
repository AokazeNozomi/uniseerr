import { apiFetch } from './client';
import type { AppSettings, MediaDomain } from './types';

export interface UpdateSettingsInput {
  allowAdultContent: boolean;
  enabledDomains: MediaDomain[];
  defaultQuota: number;
  sfwWebhookUrl?: string;
  adultWebhookUrl?: string;
  webhookSecret?: string;
}

export function getSettings(signal?: AbortSignal): Promise<AppSettings> {
  return apiFetch<AppSettings>('/api/v1/settings', { signal });
}

export function updateSettings(payload: UpdateSettingsInput): Promise<AppSettings> {
  return apiFetch<AppSettings>('/api/v1/settings', {
    method: 'PATCH',
    body: JSON.stringify(payload),
  });
}
