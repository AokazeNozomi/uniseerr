import { useQuery, type QueryClient } from '@tanstack/react-query';
import { createContext, useContext, useMemo, type ReactNode } from 'react';
import type {
  ArrAuthStatus,
  ArrBaseCreateRequestInput,
  ArrBaseMediaRequest,
  ArrBaseQueueJob,
  ArrBaseReleaseSearchResult,
  ArrCredentialsInput,
  ArrExtensionBundle,
  ArrExtensionRepo,
} from './api';
import { formatActionError } from './primitives/http';

export { formatActionError };

export const QUEUE_POLL_INTERVAL_MS = 3000;

export const TERMINAL_STATUSES: ReadonlySet<string> = new Set([
  'cancelled',
  'canceled',
  'completed',
  'done',
  'error',
  'failed',
  'ready',
]);

export function isTerminalStatus(status: string): boolean {
  return TERMINAL_STATUSES.has(status.trim().toLowerCase());
}

export function hasActiveQueueJobs(jobs: readonly ArrBaseQueueJob[] | undefined): boolean {
  return Boolean(jobs?.some((job) => !isTerminalStatus(job.status)));
}

export function hasActiveRequests(requests: readonly ArrBaseMediaRequest[] | undefined): boolean {
  return Boolean(requests?.some((request) => !isTerminalStatus(request.status)));
}

export function countActionableReviews(bundles: readonly ArrExtensionBundle[]): number {
  let count = 0;
  for (const bundle of bundles) {
    if (
      bundle.trustStatus === 'digest_changed' ||
      (bundle.installed && bundle.trustStatus === 'pending_approval')
    ) {
      count += 1;
    }
  }
  return count;
}

export interface ArrLibraryKeySource {
  id: string;
  providerId: string;
  canonicalIds?: Record<string, string>;
}

export function buildLibraryKeys(
  works: readonly ArrLibraryKeySource[] | undefined,
): ReadonlySet<string> {
  const keys = new Set<string>();
  if (!works) return keys;
  for (const work of works) {
    keys.add(`${work.providerId}:${work.id}`);
    if (work.canonicalIds) {
      for (const [provider, externalId] of Object.entries(work.canonicalIds)) {
        if (provider.trim() && externalId.trim()) {
          keys.add(`${provider}:${externalId}`);
        }
      }
    }
  }
  return keys;
}

export function buildQueuedKeys(
  jobs: readonly ArrBaseQueueJob[] | undefined,
  requests: readonly ArrBaseMediaRequest[] | undefined,
): ReadonlySet<string> {
  const keys = new Set<string>();
  for (const job of jobs ?? []) {
    if (!isTerminalStatus(job.status) && job.mediaKey) {
      keys.add(job.mediaKey);
    }
  }
  for (const request of requests ?? []) {
    if (!isTerminalStatus(request.status) && request.workCode && request.workCode.includes(':')) {
      keys.add(request.workCode);
    }
  }
  return keys;
}

export async function runWithConcurrency<T, R>(
  items: readonly T[],
  limit: number,
  worker: (item: T, index: number) => Promise<R>,
): Promise<PromiseSettledResult<R>[]> {
  if (items.length === 0) {
    return [];
  }
  const normalizedLimit = Math.min(items.length, Math.max(1, Math.floor(limit)));
  const results = new Array<PromiseSettledResult<R>>(items.length);
  let nextIndex = 0;

  const runners = Array.from({ length: normalizedLimit }, async () => {
    while (true) {
      const currentIndex = nextIndex;
      if (currentIndex >= items.length) {
        return;
      }
      nextIndex += 1;
      try {
        const value = await worker(items[currentIndex], currentIndex);
        results[currentIndex] = { status: 'fulfilled', value };
      } catch (reason) {
        results[currentIndex] = { status: 'rejected', reason };
      }
    }
  });

  await Promise.all(runners);
  return results;
}

export interface ArrQueryApi {
  getAuthStatus: (signal?: AbortSignal) => Promise<ArrAuthStatus>;
  setup: (credentials: ArrCredentialsInput, signal?: AbortSignal) => Promise<ArrAuthStatus>;
  login: (credentials: ArrCredentialsInput, signal?: AbortSignal) => Promise<ArrAuthStatus>;
  logout: (signal?: AbortSignal) => Promise<void>;
  getQueue: (signal?: AbortSignal) => Promise<ArrBaseQueueJob[]>;
  getRequests: (signal?: AbortSignal) => Promise<ArrBaseMediaRequest[]>;
  cancelRequest: (requestId: string, signal?: AbortSignal) => Promise<ArrBaseMediaRequest>;
  createRequest: (
    input: ArrBaseCreateRequestInput,
    signal?: AbortSignal,
  ) => Promise<ArrBaseMediaRequest>;
  searchReleases: (query: string, signal?: AbortSignal) => Promise<ArrBaseReleaseSearchResult[]>;
  getExtensionRepos: (signal?: AbortSignal) => Promise<ArrExtensionRepo[]>;
  addExtensionRepo: (
    input: { name?: string; indexUrl: string; ecosystem?: string },
    signal?: AbortSignal,
  ) => Promise<ArrExtensionRepo>;
  deleteExtensionRepo: (repoId: string, signal?: AbortSignal) => Promise<void>;
  syncExtensionRepo: (repoId: string, signal?: AbortSignal) => Promise<ArrExtensionBundle[]>;
  getExtensions: (signal?: AbortSignal) => Promise<ArrExtensionBundle[]>;
  installExtension: (extensionId: string, signal?: AbortSignal) => Promise<ArrExtensionBundle>;
  approveExtension: (
    extensionId: string,
    expectedSha256: string,
    signal?: AbortSignal,
  ) => Promise<ArrExtensionBundle>;
  disableExtension: (extensionId: string, signal?: AbortSignal) => Promise<ArrExtensionBundle>;
  updateExtensionSettings: (
    extensionId: string,
    settings: Record<string, unknown>,
    signal?: AbortSignal,
  ) => Promise<ArrExtensionBundle>;
  getLibrary?: (signal?: AbortSignal) => Promise<ArrLibraryKeySource[]>;
}

export const arrQueryKeys = {
  authStatus: ['auth', 'status'] as const,
  library: ['library', 'list'] as const,
  workExtras: (workId: string, providerId?: string) =>
    ['library', 'extras', providerId ?? '', workId] as const,
  queue: ['queue'] as const,
  requests: ['requests'] as const,
  extensions: ['extensions', 'list'] as const,
  extensionRepos: ['extensions', 'repos'] as const,
  catalogProviders: ['catalog', 'providers'] as const,
  catalogItems: (providerId: string, sort: string, query: string, page: number) =>
    ['catalog', 'items', providerId, sort, query, page] as const,
  catalogDetail: (providerId: string, externalId: string) =>
    ['catalog', 'detail', providerId, externalId] as const,
  settings: ['settings'] as const,
} as const;

const ArrApiContext = createContext<ArrQueryApi | null>(null);

export function ArrApiProvider({ api, children }: { api: ArrQueryApi; children: ReactNode }) {
  return <ArrApiContext.Provider value={api}>{children}</ArrApiContext.Provider>;
}

export function useArrApi(): ArrQueryApi {
  const api = useContext(ArrApiContext);
  if (!api) {
    throw new Error('useArrApi must be used within an ArrApiProvider');
  }
  return api;
}

export function useArrAuthStatus() {
  const api = useArrApi();
  return useQuery({
    queryKey: arrQueryKeys.authStatus,
    queryFn: ({ signal }) => api.getAuthStatus(signal),
    retry: false,
  });
}

export function useArrQueue(options?: { enabled?: boolean }) {
  const api = useArrApi();
  return useQuery({
    queryKey: arrQueryKeys.queue,
    queryFn: ({ signal }) => api.getQueue(signal),
    enabled: options?.enabled ?? true,
    refetchInterval: (query) =>
      hasActiveQueueJobs(query.state.data) ? QUEUE_POLL_INTERVAL_MS : false,
    refetchIntervalInBackground: false,
  });
}

export function useArrRequests(options?: { enabled?: boolean }) {
  const api = useArrApi();
  return useQuery({
    queryKey: arrQueryKeys.requests,
    queryFn: ({ signal }) => api.getRequests(signal),
    enabled: options?.enabled ?? true,
    refetchInterval: (query) =>
      hasActiveRequests(query.state.data) ? QUEUE_POLL_INTERVAL_MS : false,
    refetchIntervalInBackground: false,
  });
}

export function useArrExtensions(options?: { enabled?: boolean }) {
  const api = useArrApi();
  return useQuery({
    queryKey: arrQueryKeys.extensions,
    queryFn: ({ signal }) => api.getExtensions(signal),
    enabled: options?.enabled ?? true,
  });
}

export function useArrExtensionRepos(options?: { enabled?: boolean }) {
  const api = useArrApi();
  return useQuery({
    queryKey: arrQueryKeys.extensionRepos,
    queryFn: ({ signal }) => api.getExtensionRepos(signal),
    enabled: options?.enabled ?? true,
  });
}

export function useArrShellBadges(options?: { enabled?: boolean }) {
  const api = useArrApi();
  const enabled = options?.enabled ?? true;
  const queueQuery = useQuery({
    queryKey: arrQueryKeys.queue,
    queryFn: ({ signal }) => api.getQueue(signal),
    enabled,
    select: (jobs) => jobs.filter((job) => !isTerminalStatus(job.status)).length,
    refetchInterval: (query) =>
      hasActiveQueueJobs(query.state.data) ? QUEUE_POLL_INTERVAL_MS : false,
    refetchIntervalInBackground: false,
  });
  const requestsQuery = useQuery({
    queryKey: arrQueryKeys.requests,
    queryFn: ({ signal }) => api.getRequests(signal),
    enabled,
    select: (requests) => requests.filter((request) => !isTerminalStatus(request.status)).length,
    refetchInterval: (query) =>
      hasActiveRequests(query.state.data) ? QUEUE_POLL_INTERVAL_MS : false,
    refetchIntervalInBackground: false,
  });
  const extensionsQuery = useQuery({
    queryKey: arrQueryKeys.extensions,
    queryFn: ({ signal }) => api.getExtensions(signal),
    enabled,
    select: countActionableReviews,
  });

  return useMemo(
    () => ({
      queueCount: (queueQuery.data ?? 0) + (requestsQuery.data ?? 0),
      reviewCount: extensionsQuery.data ?? 0,
    }),
    [extensionsQuery.data, queueQuery.data, requestsQuery.data],
  );
}

const resetInFlightMap = new WeakMap<QueryClient, Promise<void>>();

export function resetArrSessionQueries(queryClient: QueryClient): Promise<void> {
  const existing = resetInFlightMap.get(queryClient);
  if (existing) {
    return existing;
  }
  const task = (async () => {
    const isSessionQuery = (query: { queryKey: readonly unknown[] }) =>
      !(query.queryKey[0] === 'auth' && query.queryKey[1] === 'status');
    await queryClient.cancelQueries({ predicate: isSessionQuery });
    queryClient.removeQueries({ predicate: isSessionQuery });
    await queryClient.refetchQueries({ queryKey: arrQueryKeys.authStatus });
    const authQuery = queryClient.getQueryCache().find({ queryKey: arrQueryKeys.authStatus });
    if (authQuery?.state.status === 'error') {
      authQuery.setState({ data: undefined, dataUpdatedAt: 0 });
    }
  })().finally(() => {
    resetInFlightMap.delete(queryClient);
  });
  resetInFlightMap.set(queryClient, task);
  return task;
}
