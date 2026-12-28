import type { QueryClient } from '@tanstack/react-query';

const ADULT_SCOPED_QUERY_KEYS = [
  ['auth-status'],
  ['discover'],
  ['search'],
  ['library'],
  ['requests'],
  ['watch-rules'],
  ['media-detail'],
  ['media-releases'],
  ['library-extras'],
] as const;

export function invalidateAdultScopedQueries(queryClient: QueryClient): Promise<unknown[]> {
  return Promise.all(
    ADULT_SCOPED_QUERY_KEYS.map((queryKey) => queryClient.invalidateQueries({ queryKey })),
  );
}
