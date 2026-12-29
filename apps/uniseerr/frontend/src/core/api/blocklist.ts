import { apiFetch } from './client';
import {
  DEFAULT_LIST_PAGE_LIMIT,
  type MediaDomain,
  type PaginatedResponse,
} from './types';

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

export interface ListBlocklistParams {
  query?: string;
  limit?: number;
  offset?: number;
}

export function listBlocklistItems(
  params?: ListBlocklistParams,
  signal?: AbortSignal,
): Promise<PaginatedResponse<BlocklistItem>> {
  const search = new URLSearchParams();
  const trimmed = params?.query?.trim() ?? '';
  if (trimmed.length > 0) {
    search.set('q', trimmed);
  }
  const limit = params?.limit;
  const offset = params?.offset;
  if (typeof limit === 'number' && (limit !== DEFAULT_LIST_PAGE_LIMIT || (typeof offset === 'number' && offset > 0))) {
    search.set('limit', String(limit));
  }
  if (typeof offset === 'number' && offset > 0) {
    search.set('offset', String(offset));
  }
  const suffix = search.toString();
  return apiFetch<PaginatedResponse<BlocklistItem>>(
    suffix ? `/api/v1/blocklist?${suffix}` : '/api/v1/blocklist',
    { signal },
  );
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
