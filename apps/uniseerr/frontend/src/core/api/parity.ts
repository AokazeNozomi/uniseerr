import { apiFetch } from './client';
import type { MediaDomain } from './types';

export interface OverrideRuleConditions {
  mediaTypes: MediaDomain[];
  providerIds: string[];
  genres: string[];
  languages: string[];
  userIds: number[];
  isAdult?: boolean | null;
  is4k?: boolean | null;
}

export interface OverrideRuleActions {
  targetInstanceId?: string | null;
  qualityProfileId?: string | null;
  rootFolderPath?: string | null;
  tags: string[];
  translate?: boolean | null;
}

export interface OverrideRule {
  id: string;
  name: string;
  priority: number;
  enabled: boolean;
  conditions: OverrideRuleConditions;
  actions: OverrideRuleActions;
  createdAt: string;
  updatedAt: string;
}

export interface OverrideRuleInput {
  name: string;
  priority: number;
  enabled: boolean;
  conditions: OverrideRuleConditions;
  actions: OverrideRuleActions;
}

export interface OverrideRuleUpdateInput {
  name?: string;
  priority?: number;
  enabled?: boolean;
  conditions?: OverrideRuleConditions;
  actions?: OverrideRuleActions;
}

export interface BlocklistItem {
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  title: string;
  isAdult: boolean;
  reason?: string;
  blockedByUserId?: string;
  blockedByUsername?: string;
  createdAt: string;
}

export interface AddBlocklistItemInput {
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  title: string;
  isAdult: boolean;
  reason?: string;
}

export function listOverrideRules(signal?: AbortSignal): Promise<{ items: OverrideRule[] }> {
  return apiFetch<{ items: OverrideRule[] }>('/api/v1/override-rules', { signal });
}

export function createOverrideRule(input: OverrideRuleInput): Promise<OverrideRule> {
  return apiFetch<OverrideRule>('/api/v1/override-rules', {
    method: 'POST',
    body: JSON.stringify(input),
  });
}

export function updateOverrideRule(
  ruleId: string,
  input: OverrideRuleUpdateInput,
): Promise<OverrideRule> {
  return apiFetch<OverrideRule>(`/api/v1/override-rules/${encodeURIComponent(ruleId)}`, {
    method: 'PATCH',
    body: JSON.stringify(input),
  });
}

export function deleteOverrideRule(ruleId: string): Promise<void> {
  return apiFetch<void>(`/api/v1/override-rules/${encodeURIComponent(ruleId)}`, {
    method: 'DELETE',
  });
}

export function listBlocklistItems(
  query?: string,
  signal?: AbortSignal,
): Promise<{ items: BlocklistItem[] }> {
  const trimmed = query?.trim() ?? '';
  const suffix = trimmed.length > 0 ? `?q=${encodeURIComponent(trimmed)}` : '';
  return apiFetch<{ items: BlocklistItem[] }>(`/api/v1/blocklist${suffix}`, { signal });
}

export function addBlocklistItem(input: AddBlocklistItemInput): Promise<BlocklistItem> {
  return apiFetch<BlocklistItem>('/api/v1/blocklist', {
    method: 'POST',
    body: JSON.stringify(input),
  });
}

export function removeBlocklistItem(
  item: Pick<BlocklistItem, 'mediaType' | 'providerId' | 'externalId'>,
): Promise<void> {
  return apiFetch<void>(
    `/api/v1/blocklist/${encodeURIComponent(item.mediaType)}/${encodeURIComponent(item.providerId)}/${encodeURIComponent(item.externalId)}`,
    { method: 'DELETE' },
  );
}
