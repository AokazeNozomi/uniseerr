import { apiFetch } from './client';
import type {
  CatalogBrowseResponse,
  DiscoverFilter,
  DiscoverProvidersResponse,
  DiscoverResponse,
  MediaDetail,
  MediaDomain,
  SearchResponse,
} from './types';

export function getDiscoverProviders(signal?: AbortSignal): Promise<DiscoverProvidersResponse> {
  return apiFetch<DiscoverProvidersResponse>('/api/v1/discover/providers', { signal });
}

export function getDiscover(
  {
    mediaType = 'all',
    page = 1,
    railOffset = 0,
    railLimit = 6,
  }: {
    mediaType?: DiscoverFilter;
    page?: number;
    railOffset?: number;
    railLimit?: number;
  },
  signal?: AbortSignal,
): Promise<DiscoverResponse> {
  const params = new URLSearchParams({
    mediaType,
    page: String(page),
    railOffset: String(railOffset),
    railLimit: String(railLimit),
  });
  return apiFetch<DiscoverResponse>(`/api/v1/discover?${params.toString()}`, { signal });
}

export function browseCatalog(
  {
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
  },
  signal?: AbortSignal,
): Promise<CatalogBrowseResponse> {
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
  return apiFetch<CatalogBrowseResponse>(`/api/v1/catalog/browse?${params.toString()}`, { signal });
}

export function searchCatalog(
  {
    query,
    mediaType,
    providerId,
    page = 1,
  }: {
    query: string;
    mediaType?: DiscoverFilter;
    providerId?: string;
    page?: number;
  },
  signal?: AbortSignal,
): Promise<SearchResponse> {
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
  return apiFetch<SearchResponse>(`/api/v1/search?${params.toString()}`, { signal });
}

export function getMediaDetail(
  mediaType: MediaDomain,
  providerId: string,
  externalId: string,
  signal?: AbortSignal,
): Promise<MediaDetail> {
  return apiFetch<MediaDetail>(
    `/api/v1/discover/${encodeURIComponent(mediaType)}/${encodeURIComponent(providerId)}/${encodeURIComponent(externalId)}`,
    { signal },
  );
}
