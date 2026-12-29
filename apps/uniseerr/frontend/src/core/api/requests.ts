import { apiFetch } from './client';
import {
  DEFAULT_LIST_PAGE_LIMIT,
  type LibrarySyncSummary,
  type MediaDomain,
  type MediaRequest,
  type PaginatedResponse,
  type RequestOptionsResponse,
} from './types';

export interface ListRequestsParams {
  status?: string;
  query?: string;
  limit?: number;
  offset?: number;
}

export function listRequests(
  params?: ListRequestsParams,
  signal?: AbortSignal,
): Promise<PaginatedResponse<MediaRequest>> {
  const search = new URLSearchParams();
  if (params?.status) {
    search.set('status', params.status);
  }
  const trimmedQuery = params?.query?.trim();
  if (trimmedQuery) {
    search.set('q', trimmedQuery);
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
  return apiFetch<PaginatedResponse<MediaRequest>>(
    suffix ? `/api/v1/requests?${suffix}` : '/api/v1/requests',
    { signal },
  );
}

export async function fetchActiveRequestCount(signal?: AbortSignal): Promise<number> {
  const [activePage, pendingPage] = await Promise.all([
    listRequests({ status: 'active', limit: 1 }, signal),
    listRequests({ status: 'pending', limit: 1 }, signal),
  ]);
  const activeTotal = typeof activePage.total === 'number' ? activePage.total : 0;
  const pendingTotal = typeof pendingPage.total === 'number' ? pendingPage.total : 0;
  return activeTotal + pendingTotal;
}

export function getRequestOptions(
  mediaType: MediaDomain,
  isAdult: boolean,
  signal?: AbortSignal,
): Promise<RequestOptionsResponse> {
  return apiFetch<RequestOptionsResponse>(
    `/api/v1/requests/options?mediaType=${encodeURIComponent(mediaType)}&isAdult=${isAdult ? 'true' : 'false'}`,
    { signal },
  );
}

export function createRequest(payload: Record<string, unknown>): Promise<MediaRequest> {
  return apiFetch<MediaRequest>('/api/v1/requests', {
    method: 'POST',
    body: JSON.stringify(payload),
  });
}

export function requestMediaTranslation(payload: Record<string, unknown>): Promise<MediaRequest> {
  return apiFetch<MediaRequest>('/api/v1/requests/translate', {
    method: 'POST',
    body: JSON.stringify(payload),
  });
}

export function requestExistingTranslation(id: string): Promise<MediaRequest> {
  return apiFetch<MediaRequest>(`/api/v1/requests/${encodeURIComponent(id)}/translate`, {
    method: 'POST',
  });
}

export function performRequestAction(
  id: string,
  action: 'approve' | 'decline' | 'cancel' | 'dispatch',
  targetInstanceId?: string,
): Promise<unknown> {
  return apiFetch(`/api/v1/requests/${encodeURIComponent(id)}/${action}`, {
    method: 'POST',
    body:
      (action === 'approve' || action === 'dispatch') && targetInstanceId
        ? JSON.stringify({ targetInstanceId })
        : undefined,
  });
}

export function updateRequest(
  id: string,
  payload: Record<string, unknown>,
): Promise<MediaRequest> {
  return apiFetch<MediaRequest>(`/api/v1/requests/${encodeURIComponent(id)}`, {
    method: 'PATCH',
    body: JSON.stringify(payload),
  });
}

export function deleteRequest(id: string): Promise<void> {
  return apiFetch<void>(`/api/v1/requests/${encodeURIComponent(id)}`, {
    method: 'DELETE',
  });
}

export function syncLibrary(): Promise<LibrarySyncSummary> {
  return apiFetch<LibrarySyncSummary>('/api/v1/library/sync', {
    method: 'POST',
  });
}
