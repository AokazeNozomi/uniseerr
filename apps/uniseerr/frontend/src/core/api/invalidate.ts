import type { QueryClient } from '@tanstack/react-query';
import { queryKeys } from './queryKeys';

const ADULT_POLICY_QUERY_KEYS = [
  queryKeys.authStatus,
  queryKeys.discover,
  queryKeys.discoverProviders,
  queryKeys.catalogBrowse,
  queryKeys.search,
  queryKeys.requests,
  queryKeys.mediaDetailAll,
  queryKeys.extensions,
  queryKeys.extensionSettingsAll,
  queryKeys.adminBlocklistAll,
  queryKeys.adminOverrideRules,
  queryKeys.issuesAll,
  queryKeys.issueAll,
  queryKeys.requestOptionsAll,
] as const;

export function invalidateCatalogQueries(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all([
    queryClient.invalidateQueries({ queryKey: queryKeys.discover }),
    queryClient.invalidateQueries({ queryKey: queryKeys.catalogBrowse }),
    queryClient.invalidateQueries({ queryKey: queryKeys.search }),
    queryClient.invalidateQueries({ queryKey: queryKeys.mediaDetailAll }),
  ]);
}

export function invalidateRequestMutation(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all([
    queryClient.invalidateQueries({ queryKey: queryKeys.requests }),
    queryClient.invalidateQueries({ queryKey: queryKeys.authStatus }),
    invalidateCatalogQueries(queryClient),
  ]);
}

export function invalidateInstanceMutation(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all([
    queryClient.invalidateQueries({ queryKey: queryKeys.adminInstances }),
    queryClient.invalidateQueries({ queryKey: queryKeys.requestOptionsAll }),
    queryClient.invalidateQueries({ queryKey: queryKeys.requests }),
    invalidateCatalogQueries(queryClient),
  ]);
}

export function invalidateBlocklistMutation(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all([
    queryClient.invalidateQueries({ queryKey: queryKeys.adminBlocklistAll }),
    invalidateCatalogQueries(queryClient),
  ]);
}

export function invalidateExtensionMutation(
  queryClient: QueryClient,
  extensionId?: string,
): Promise<unknown[]> {
  const tasks: Promise<unknown>[] = [
    queryClient.invalidateQueries({ queryKey: queryKeys.extensions }),
    queryClient.invalidateQueries({ queryKey: queryKeys.discoverProviders }),
    invalidateCatalogQueries(queryClient),
  ];
  if (extensionId) {
    tasks.push(queryClient.invalidateQueries({ queryKey: queryKeys.extensionSettings(extensionId) }));
  }
  return Promise.all(tasks);
}

export function invalidateAdultPolicy(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all(
    ADULT_POLICY_QUERY_KEYS.map((queryKey) => queryClient.invalidateQueries({ queryKey })),
  );
}
