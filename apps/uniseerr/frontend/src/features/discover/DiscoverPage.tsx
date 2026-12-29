import { useInfiniteQuery, useQuery } from '@tanstack/react-query';
import { AlertTriangle, ArrowLeft, Compass, RefreshCw, Search, X } from 'lucide-react';
import { useEffect, useMemo } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import {
  browseCatalog,
  getDiscover,
  getDiscoverProviders,
  searchCatalog,
} from '../../core/api/catalog';
import { queryKeys } from '../../core/api/queryKeys';
import {
  MEDIA_DOMAINS,
  rawRailIdForProvider,
  type DiscoverFilter,
  type DiscoverRail,
  type FailedProvider,
  type MediaDomain,
} from '../../core/api/types';
import { CatalogGridView } from './CatalogGridView';
import { DiscoverRailsView } from './DiscoverRailsView';

const RAIL_BATCH_SIZE = 6;
const BROWSE_PAGE_SIZE = 24;

function parseDiscoverFilter(raw: string | null): DiscoverFilter {
  const normalized = (raw ?? 'all').trim().toLowerCase();
  const match = MEDIA_DOMAINS.find((entry) => entry.value === normalized);
  return match ? match.value : 'all';
}

function parsePositivePage(raw: string | null): number {
  const parsed = Number(raw);
  return Number.isInteger(parsed) && parsed >= 1 ? parsed : 1;
}

function FailedProvidersBar({
  failedProviders,
  providerNames,
  onRetry,
  retrying,
}: {
  failedProviders: FailedProvider[];
  providerNames: ReadonlyMap<string, string>;
  onRetry: () => void;
  retrying: boolean;
}) {
  if (failedProviders.length === 0) {
    return null;
  }

  return (
    <div className="flex flex-wrap gap-2" role="status" aria-live="polite">
      {failedProviders.map((entry) => (
        <div
          key={entry.id}
          className="inline-flex max-w-full items-center gap-2 rounded-xl border border-amber-500/35 bg-amber-950/30 px-3 py-1.5 text-xs text-amber-100"
        >
          <AlertTriangle className="h-3.5 w-3.5 shrink-0 text-amber-300" aria-hidden="true" />
          <span className="truncate font-semibold">{providerNames.get(entry.id) ?? entry.id}</span>
          <span className="hidden truncate text-amber-200/80 sm:inline">{entry.message}</span>
          <button
            type="button"
            disabled={retrying}
            onClick={onRetry}
            className="inline-flex shrink-0 items-center gap-1 rounded-lg bg-amber-500/20 px-2 py-0.5 text-[11px] font-semibold text-amber-100 transition hover:bg-amber-500/30 disabled:opacity-50"
          >
            <RefreshCw className={`h-3 w-3 ${retrying ? 'animate-spin' : ''}`} aria-hidden="true" />
            Retry
          </button>
        </div>
      ))}
    </div>
  );
}

export function DiscoverPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const [searchParams, setSearchParams] = useSearchParams();

  const rawActiveFilter = parseDiscoverFilter(searchParams.get('mediaType'));
  const submittedQuery = (searchParams.get('q') ?? '').trim();
  const selectedProviderId = (searchParams.get('provider') ?? '').trim();
  const selectedRailId = (searchParams.get('rail') ?? '').trim();
  const selectedRailTitle = (searchParams.get('railTitle') ?? '').trim();
  const browsePage = parsePositivePage(searchParams.get('page'));

  const isSearching = submittedQuery.length > 0;
  const isBrowsing = !isSearching && (selectedProviderId.length > 0 || selectedRailId.length > 0);
  const isDiscoverRails = !isSearching && !isBrowsing;

  const providersQuery = useQuery({
    queryKey: queryKeys.discoverProviders,
    queryFn: ({ signal }) => getDiscoverProviders(signal),
    retry: false,
  });

  const providerNames = useMemo(() => {
    const map = new Map<string, string>();
    const items = providersQuery.data?.items;
    if (Array.isArray(items)) {
      for (const provider of items) {
        map.set(provider.id, provider.name);
      }
    }
    return map;
  }, [providersQuery.data]);

  const discoverFilters = useMemo(() => {
    const filters: { value: DiscoverFilter; label: string }[] = [{ value: 'all', label: 'All' }];
    const seen = new Set<MediaDomain>();
    const labelMap = new Map(MEDIA_DOMAINS.map((entry) => [entry.value, entry.label]));
    for (const provider of providersQuery.data?.items ?? []) {
      for (const domain of provider.media ?? []) {
        const label = labelMap.get(domain);
        if (label && !seen.has(domain)) {
          seen.add(domain);
          filters.push({ value: domain, label });
        }
      }
    }
    return filters;
  }, [providersQuery.data]);

  const hasStaleFilter =
    providersQuery.isSuccess &&
    isDiscoverRails &&
    rawActiveFilter !== 'all' &&
    !discoverFilters.some((filter) => filter.value === rawActiveFilter);
  const activeFilter: DiscoverFilter = hasStaleFilter ? 'all' : rawActiveFilter;

  useEffect(() => {
    if (!hasStaleFilter) {
      return;
    }
    const next = new URLSearchParams(searchParams);
    next.delete('mediaType');
    setSearchParams(next, { replace: true });
  }, [hasStaleFilter, searchParams, setSearchParams]);

  const discoverQuery = useInfiniteQuery({
    queryKey: queryKeys.discoverRails(activeFilter, RAIL_BATCH_SIZE),
    enabled: isDiscoverRails,
    initialPageParam: 0,
    queryFn: ({ pageParam, signal }) =>
      getDiscover(
        {
          mediaType: activeFilter,
          railOffset: pageParam,
          railLimit: RAIL_BATCH_SIZE,
        },
        signal,
      ),
    getNextPageParam: (lastPage, allPages) =>
      lastPage.hasMoreRails ? allPages.length * RAIL_BATCH_SIZE : undefined,
  });

  const searchQuery = useQuery({
    queryKey: queryKeys.searchPage({
      query: submittedQuery,
      mediaType: activeFilter,
      providerId: selectedProviderId,
      page: browsePage,
    }),
    enabled: isSearching,
    queryFn: ({ signal }) =>
      searchCatalog(
        {
          query: submittedQuery,
          mediaType: activeFilter,
          providerId: selectedProviderId || undefined,
          page: browsePage,
        },
        signal,
      ),
  });

  const browseQuery = useQuery({
    queryKey: queryKeys.catalogBrowsePage({
      mediaType: activeFilter,
      providerId: selectedProviderId,
      railId: selectedRailId,
      page: browsePage,
    }),
    enabled: isBrowsing,
    queryFn: ({ signal }) =>
      browseCatalog(
        {
          mediaType: activeFilter,
          providerId: selectedProviderId || undefined,
          rail: selectedRailId || undefined,
          page: browsePage,
          limit: BROWSE_PAGE_SIZE,
        },
        signal,
      ),
  });

  const { displayedRails, displayedFallbackItems, discoverFailedProviders } = useMemo(() => {
    const pages = discoverQuery.data?.pages ?? [];
    const seenRailIds = new Set<string>();
    const rails: DiscoverRail[] = [];
    const seenFailedIds = new Set<string>();
    const failed: FailedProvider[] = [];

    for (const page of pages) {
      for (const rail of page.rails ?? []) {
        if (!seenRailIds.has(rail.id)) {
          seenRailIds.add(rail.id);
          rails.push(rail);
        }
      }
      for (const entry of page.failedProviders ?? []) {
        if (!seenFailedIds.has(entry.id)) {
          seenFailedIds.add(entry.id);
          failed.push(entry);
        }
      }
    }

    return {
      displayedRails: rails,
      displayedFallbackItems: pages[0]?.items ?? [],
      discoverFailedProviders: failed,
    };
  }, [discoverQuery.data]);

  function updateParams(mutator: (params: URLSearchParams) => void) {
    const next = new URLSearchParams(searchParams);
    mutator(next);
    setSearchParams(next);
  }

  function handleFilterChange(filter: DiscoverFilter) {
    updateParams((params) => {
      if (filter === 'all') {
        params.delete('mediaType');
      } else {
        params.set('mediaType', filter);
      }
      params.delete('page');
      params.delete('rail');
      params.delete('railTitle');
    });
  }

  function handleSeeAllRail(rail: DiscoverRail) {
    if (!rail.providerId) {
      return;
    }
    const rawRail = rawRailIdForProvider(rail);
    updateParams((params) => {
      params.set('provider', rail.providerId!);
      params.set('rail', rawRail);
      params.set('railTitle', rail.title);
      params.delete('q');
      params.delete('page');
      if (rail.mediaType) {
        params.set('mediaType', rail.mediaType);
      }
    });
  }

  function handleClearBrowse() {
    updateParams((params) => {
      params.delete('provider');
      params.delete('rail');
      params.delete('railTitle');
      params.delete('page');
    });
  }

  function handlePageChange(nextPage: number) {
    updateParams((params) => {
      if (nextPage <= 1) {
        params.delete('page');
      } else {
        params.set('page', String(nextPage));
      }
    });
  }

  const searchResults = searchQuery.data?.items ?? [];
  const browseResults = browseQuery.data?.items ?? [];
  const searchHasMore = searchQuery.data?.hasMore ?? searchResults.length > 0;
  const browseHasMore = browseQuery.data?.hasMore ?? browseResults.length > 0;

  const activeFailedProviders: FailedProvider[] = isSearching
    ? searchQuery.data?.failedProviders ?? []
    : isBrowsing
      ? browseQuery.data?.failedProviders ?? []
      : discoverFailedProviders;

  const headingLabel = isSearching
    ? `Results for "${submittedQuery}"`
    : isBrowsing
      ? selectedRailTitle || providerNames.get(selectedProviderId) || selectedProviderId || 'Browse'
      : 'Discover';

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex min-w-0 items-center gap-3">
          {isBrowsing ? (
            <button
              type="button"
              onClick={handleClearBrowse}
              aria-label="Back to Discover"
              className="inline-flex h-9 w-9 shrink-0 items-center justify-center rounded-xl border border-slate-700/80 bg-[#141c2f] text-slate-300 transition hover:border-slate-600 hover:text-white"
            >
              <ArrowLeft className="h-4 w-4" aria-hidden="true" />
            </button>
          ) : null}
          <h1 className="truncate text-2xl font-bold tracking-tight text-white">{headingLabel}</h1>
          {isSearching && !searchQuery.isLoading && !searchQuery.isError ? (
            <span className="shrink-0 rounded-full border border-slate-700/70 bg-[#141c2f] px-2.5 py-0.5 text-xs font-medium text-slate-300">
              {searchQuery.data?.total ?? searchResults.length}
            </span>
          ) : null}
        </div>

        <div className="flex flex-wrap items-center gap-2">
          {selectedProviderId && !isSearching ? (
            <button
              type="button"
              onClick={handleClearBrowse}
              className="inline-flex items-center gap-1.5 rounded-full border border-sky-400/40 bg-sky-500/15 px-3 py-1 text-xs font-medium text-sky-200 transition hover:bg-sky-500/25"
            >
              {providerNames.get(selectedProviderId) ?? selectedProviderId}
              <X className="h-3 w-3" aria-hidden="true" />
            </button>
          ) : null}
        </div>
      </div>

      <div
        className="scrollbar-none flex gap-2 overflow-x-auto pb-1"
        role="tablist"
        aria-label="Media domains"
      >
        {discoverFilters.map((filter) => {
          const active = activeFilter === filter.value;
          return (
            <button
              key={filter.value}
              type="button"
              role="tab"
              aria-selected={active}
              onClick={() => handleFilterChange(filter.value)}
              className={`shrink-0 rounded-full px-4 py-1.5 text-sm font-medium transition ${
                active
                  ? 'bg-sky-600 text-white shadow-md shadow-sky-950/50'
                  : 'border border-slate-700/70 bg-[#141c2f] text-slate-300 hover:border-slate-600 hover:text-white'
              }`}
            >
              {filter.label}
            </button>
          );
        })}
      </div>

      <FailedProvidersBar
        failedProviders={activeFailedProviders}
        providerNames={providerNames}
        retrying={
          isSearching
            ? searchQuery.isFetching
            : isBrowsing
              ? browseQuery.isFetching
              : discoverQuery.isFetching
        }
        onRetry={() => {
          if (isSearching) {
            void searchQuery.refetch();
          } else if (isBrowsing) {
            void browseQuery.refetch();
          } else {
            void discoverQuery.refetch();
          }
        }}
      />

      {isSearching ? (
        <CatalogGridView
          items={searchResults}
          hasMore={searchHasMore}
          page={browsePage}
          isLoading={searchQuery.isLoading}
          isError={searchQuery.isError}
          error={searchQuery.error}
          isFetching={searchQuery.isFetching}
          errorFallbackMessage="Unable to query providers."
          emptyIcon={Search}
          emptyTitle="No matches found"
          emptyDescription={`No titles matched "${submittedQuery}" with the active filters.`}
          effectiveAllowAdult={auth.effectiveAllowAdult}
          activeFilter={activeFilter}
          showSourceLabel
          onRetry={() => void searchQuery.refetch()}
          onPageChange={handlePageChange}
        />
      ) : isBrowsing ? (
        <CatalogGridView
          items={browseResults}
          hasMore={browseHasMore}
          page={browsePage}
          isLoading={browseQuery.isLoading}
          isError={browseQuery.isError}
          error={browseQuery.error}
          isFetching={browseQuery.isFetching}
          errorFallbackMessage="Unable to browse this source."
          emptyIcon={Compass}
          emptyTitle="No titles returned"
          emptyDescription="Try a different page or domain filter."
          effectiveAllowAdult={auth.effectiveAllowAdult}
          activeFilter={activeFilter}
          showSourceLabel={!selectedProviderId}
          onRetry={() => void browseQuery.refetch()}
          onPageChange={handlePageChange}
        />
      ) : (
        <DiscoverRailsView
          rails={displayedRails}
          fallbackItems={displayedFallbackItems}
          isLoading={discoverQuery.isLoading}
          isError={discoverQuery.isError}
          error={discoverQuery.error}
          isFetchingNextPage={discoverQuery.isFetchingNextPage}
          isFetchNextPageError={discoverQuery.isFetchNextPageError}
          hasNextPage={Boolean(discoverQuery.hasNextPage)}
          effectiveAllowAdult={auth.effectiveAllowAdult}
          activeFilter={activeFilter}
          isAdmin={isAdmin}
          onSeeAll={handleSeeAllRail}
          onRetryInitial={() => void discoverQuery.refetch()}
          onLoadMore={() => void discoverQuery.fetchNextPage()}
        />
      )}
    </div>
  );
}
