import type { QueryClient } from '@tanstack/react-query';

const ADULT_SCOPED_QUERY_KEYS = [
  ['auth-status'],
  ['discover'],
  ['discover-providers'],
  ['catalog-browse'],
  ['search'],
  ['requests'],
  ['media-detail'],
  ['extensions'],
  ['extension-settings'],
  ['admin-blocklist'],
  ['admin-override-rules'],
  ['issues'],
  ['issue'],
  ['request-options'],
] as const;

export function invalidateAdultScopedQueries(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all(
    ADULT_SCOPED_QUERY_KEYS.map((queryKey) => queryClient.invalidateQueries({ queryKey })),
  );
}

export function invalidateExtensionQueries(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all([
    queryClient.invalidateQueries({ queryKey: ['extensions'] }),
    queryClient.invalidateQueries({ queryKey: ['discover-providers'] }),
    queryClient.invalidateQueries({ queryKey: ['discover'] }),
    queryClient.invalidateQueries({ queryKey: ['catalog-browse'] }),
    queryClient.invalidateQueries({ queryKey: ['search'] }),
  ]);
}
