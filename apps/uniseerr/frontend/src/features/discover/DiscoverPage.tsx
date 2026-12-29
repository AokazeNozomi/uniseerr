import { useQuery } from '@tanstack/react-query';
import {
  AlertTriangle,
  ArrowLeft,
  ArrowRight,
  ChevronLeft,
  ChevronRight,
  Compass,
  Loader2,
  Puzzle,
  RefreshCw,
  Search,
  X,
} from 'lucide-react';
import { useEffect, useMemo, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { browseCatalog, getDiscover, getDiscoverProviders, searchCatalog } from '../../core/api/extensions';
import {
  MEDIA_DOMAINS,
  mediaItemKey,
  rawRailIdForProvider,
  type DiscoverFilter,
  type DiscoverRail,
  type FailedProvider,
  type MediaDomain,
  type MediaItem,
} from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { MediaCard } from '../../core/ui/MediaCard';
import { PosterRailSkeleton, PosterSkeleton } from '../../core/ui/PosterSkeleton';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';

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

function DiscoverRailSection({
  rail,
  effectiveAllowAdult,
  activeFilter,
  onSeeAll,
}: {
  rail: DiscoverRail;
  effectiveAllowAdult: boolean;
  activeFilter: DiscoverFilter;
  onSeeAll?: (rail: DiscoverRail) => void;
}) {
  const scrollContainerRef = useRef<HTMLDivElement | null>(null);

  function scrollByDirection(direction: -1 | 1) {
    const container = scrollContainerRef.current;
    if (!container) {
      return;
    }
    const distance = Math.max(container.clientWidth * 0.8, 320);
    container.scrollBy({ left: direction * distance, behavior: 'smooth' });
  }

  return (
    <section className="space-y-3">
      <div className="flex items-center justify-between gap-3">
        <h2 className="truncate text-lg font-semibold text-white">{rail.title}</h2>
        <div className="flex shrink-0 items-center gap-1.5">
          {rail.providerId && onSeeAll ? (
            <button
              type="button"
              onClick={() => onSeeAll(rail)}
              className="inline-flex items-center gap-1 rounded-lg px-2.5 py-1 text-xs font-medium text-sky-300 transition hover:bg-sky-500/15 hover:text-sky-200"
            >
              See all
              <ArrowRight className="h-3.5 w-3.5" aria-hidden="true" />
            </button>
          ) : null}
          <div className="hidden items-center gap-1 sm:flex">
            <button
              type="button"
              onClick={() => scrollByDirection(-1)}
              aria-label={`Scroll ${rail.title} left`}
              className="rounded-lg border border-slate-800 bg-[#141c2f] p-1 text-slate-400 transition hover:border-slate-700 hover:text-white"
            >
              <ChevronLeft className="h-4 w-4" aria-hidden="true" />
            </button>
            <button
              type="button"
              onClick={() => scrollByDirection(1)}
              aria-label={`Scroll ${rail.title} right`}
              className="rounded-lg border border-slate-800 bg-[#141c2f] p-1 text-slate-400 transition hover:border-slate-700 hover:text-white"
            >
              <ChevronRight className="h-4 w-4" aria-hidden="true" />
            </button>
          </div>
        </div>
      </div>

      <div
        ref={scrollContainerRef}
        className="scrollbar-none flex snap-x snap-mandatory gap-4 overflow-x-auto pb-2"
      >
        {rail.items.map((item) => (
          <MediaCard
            key={`${rail.id}:${mediaItemKey(item)}`}
            item={item}
            effectiveAllowAdult={effectiveAllowAdult}
            showSourceLabel={!rail.providerId}
            showDomainLabel={activeFilter === 'all' && !rail.mediaType}
            className="w-36 shrink-0 snap-start sm:w-40 md:w-44"
          />
        ))}
      </div>
    </section>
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

  const [railPaging, setRailPaging] = useState<{ filter: DiscoverFilter; offset: number }>({
    filter: rawActiveFilter,
    offset: 0,
  });
  const [accumulatedRails, setAccumulatedRails] = useState<DiscoverRail[]>([]);
  const [fallbackItems, setFallbackItems] = useState<MediaItem[]>([]);
  const [hasMoreRails, setHasMoreRails] = useState(false);

  const providersQuery = useQuery({
    queryKey: ['discover-providers'],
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
  const railOffset = railPaging.filter === activeFilter ? railPaging.offset : 0;

  useEffect(() => {
    if (!hasStaleFilter) {
      return;
    }
    const next = new URLSearchParams(searchParams);
    next.delete('mediaType');
    setSearchParams(next, { replace: true });
  }, [hasStaleFilter, searchParams, setSearchParams]);

  useEffect(() => {
    setRailPaging({ filter: activeFilter, offset: 0 });
    setAccumulatedRails([]);
    setFallbackItems([]);
    setHasMoreRails(false);
  }, [activeFilter]);

  const discoverQuery = useQuery({
    queryKey: ['discover', activeFilter, railOffset, RAIL_BATCH_SIZE],
    enabled: isDiscoverRails,
    queryFn: () =>
      getDiscover({
        mediaType: activeFilter,
        railOffset,
        railLimit: RAIL_BATCH_SIZE,
      }),
  });

  useEffect(() => {
    if (!isDiscoverRails || !discoverQuery.data) {
      return;
    }
    const batchRails = discoverQuery.data.rails ?? [];
    const batchItems = discoverQuery.data.items ?? [];
    setHasMoreRails(Boolean(discoverQuery.data.hasMoreRails));
    if (railOffset === 0) {
      setAccumulatedRails(batchRails);
      setFallbackItems(batchItems);
    } else {
      setAccumulatedRails((previous) => {
        const seenIds = new Set(previous.map((rail) => rail.id));
        const appended = batchRails.filter((rail) => !seenIds.has(rail.id));
        return appended.length > 0 ? [...previous, ...appended] : previous;
      });
    }
  }, [discoverQuery.data, isDiscoverRails, railOffset]);

  const searchQuery = useQuery({
    queryKey: ['search', submittedQuery, activeFilter, selectedProviderId, browsePage],
    enabled: isSearching,
    queryFn: () =>
      searchCatalog({
        query: submittedQuery,
        mediaType: activeFilter,
        providerId: selectedProviderId || undefined,
        page: browsePage,
      }),
  });

  const browseQuery = useQuery({
    queryKey: ['catalog-browse', activeFilter, selectedProviderId, selectedRailId, browsePage],
    enabled: isBrowsing,
    queryFn: () =>
      browseCatalog({
        mediaType: activeFilter,
        providerId: selectedProviderId || undefined,
        rail: selectedRailId || undefined,
        page: browsePage,
        limit: BROWSE_PAGE_SIZE,
      }),
  });

  function updateParams(mutator: (params: URLSearchParams) => void) {
    const next = new URLSearchParams(searchParams);
    mutator(next);
    setSearchParams(next);
  }

  function handleFilterChange(filter: DiscoverFilter) {
    setRailPaging({ filter, offset: 0 });
    setAccumulatedRails([]);
    setFallbackItems([]);
    setHasMoreRails(false);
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

  const displayedRails = railOffset === 0 ? (discoverQuery.data?.rails ?? accumulatedRails) : accumulatedRails;
  const displayedFallbackItems = railOffset === 0 ? (discoverQuery.data?.items ?? fallbackItems) : fallbackItems;
  const searchResults = searchQuery.data?.items ?? [];
  const browseResults = browseQuery.data?.items ?? [];

  const activeFailedProviders: FailedProvider[] = isSearching
    ? searchQuery.data?.failedProviders ?? []
    : isBrowsing
      ? browseQuery.data?.failedProviders ?? []
      : discoverQuery.data?.failedProviders ?? [];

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
        searchQuery.isLoading ? (
          <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
            {Array.from({ length: 12 }, (_, index) => (
              <PosterSkeleton key={index} />
            ))}
          </div>
        ) : searchQuery.isError ? (
          <QueryErrorBanner
            error={searchQuery.error}
            fallbackMessage="Unable to query providers."
            onRetry={() => void searchQuery.refetch()}
          />
        ) : searchResults.length === 0 ? (
          <EmptyState
            icon={Search}
            title="No matches found"
            description={`No titles matched "${submittedQuery}" with the active filters.`}
          />
        ) : (
          <div className="space-y-6">
            <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
              {searchResults.map((item) => (
                <MediaCard
                  key={mediaItemKey(item)}
                  item={item}
                  effectiveAllowAdult={auth.effectiveAllowAdult}
                  showSourceLabel
                  showDomainLabel={activeFilter === 'all'}
                />
              ))}
            </div>
            {(browsePage > 1 || searchResults.length >= BROWSE_PAGE_SIZE) ? (
              <div className="flex items-center justify-center gap-3">
                <button
                  type="button"
                  disabled={browsePage <= 1 || searchQuery.isFetching}
                  onClick={() => updateParams((params) => params.set('page', String(browsePage - 1)))}
                  className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
                >
                  Previous
                </button>
                <span className="text-xs text-slate-400">Page {browsePage}</span>
                <button
                  type="button"
                  disabled={searchResults.length < BROWSE_PAGE_SIZE || searchQuery.isFetching}
                  onClick={() => updateParams((params) => params.set('page', String(browsePage + 1)))}
                  className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
                >
                  Next
                </button>
              </div>
            ) : null}
          </div>
        )
      ) : isBrowsing ? (
        browseQuery.isLoading ? (
          <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
            {Array.from({ length: 12 }, (_, index) => (
              <PosterSkeleton key={index} />
            ))}
          </div>
        ) : browseQuery.isError ? (
          <QueryErrorBanner
            error={browseQuery.error}
            fallbackMessage="Unable to browse this source."
            onRetry={() => void browseQuery.refetch()}
          />
        ) : browseResults.length === 0 ? (
          <EmptyState
            icon={Compass}
            title="No titles returned"
            description="Try a different page or domain filter."
          />
        ) : (
          <div className="space-y-6">
            <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
              {browseResults.map((item) => (
                <MediaCard
                  key={mediaItemKey(item)}
                  item={item}
                  effectiveAllowAdult={auth.effectiveAllowAdult}
                  showSourceLabel={!selectedProviderId}
                  showDomainLabel={activeFilter === 'all'}
                />
              ))}
            </div>
            <div className="flex items-center justify-center gap-3">
              <button
                type="button"
                disabled={browsePage <= 1 || browseQuery.isFetching}
                onClick={() => updateParams((params) => params.set('page', String(browsePage - 1)))}
                className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
              >
                Previous
              </button>
              <span className="text-xs text-slate-400">Page {browsePage}</span>
              <button
                type="button"
                disabled={browseResults.length < BROWSE_PAGE_SIZE || browseQuery.isFetching}
                onClick={() => updateParams((params) => params.set('page', String(browsePage + 1)))}
                className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
              >
                Next
              </button>
            </div>
          </div>
        )
      ) : discoverQuery.isLoading && railOffset === 0 ? (
        <div className="space-y-8">
          <PosterRailSkeleton />
          <PosterRailSkeleton />
        </div>
      ) : discoverQuery.isError && displayedRails.length === 0 && displayedFallbackItems.length === 0 ? (
        <QueryErrorBanner
          error={discoverQuery.error}
          fallbackMessage="Provider request failed."
          onRetry={() => void discoverQuery.refetch()}
        />
      ) : displayedRails.length === 0 && displayedFallbackItems.length === 0 && !hasMoreRails ? (
        <EmptyState
          icon={Compass}
          title="Nothing to discover yet"
          description={
            isAdmin
              ? 'Enable or install a metadata extension to populate discovery rails.'
              : 'No discovery sources are currently available.'
          }
          action={
            isAdmin ? (
              <Link
                to="/extensions"
                className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500"
              >
                <Puzzle className="h-4 w-4" aria-hidden="true" />
                Manage Extensions
              </Link>
            ) : undefined
          }
        />
      ) : (
        <div className="space-y-9">
          {displayedRails.length === 0 && displayedFallbackItems.length === 0 && hasMoreRails ? (
            <p className="rounded-2xl border border-slate-800 bg-[#101625] px-4 py-6 text-center text-sm text-slate-400">
              No items in the first rails yet. Load more rails below to keep browsing.
            </p>
          ) : null}

          {displayedRails.map((rail) => (
            <DiscoverRailSection
              key={rail.id}
              rail={rail}
              effectiveAllowAdult={auth.effectiveAllowAdult}
              activeFilter={activeFilter}
              onSeeAll={rail.providerId ? handleSeeAllRail : undefined}
            />
          ))}

          {displayedRails.length === 0 && displayedFallbackItems.length > 0 ? (
            <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
              {displayedFallbackItems.map((item) => (
                <MediaCard
                  key={mediaItemKey(item)}
                  item={item}
                  effectiveAllowAdult={auth.effectiveAllowAdult}
                  showSourceLabel
                  showDomainLabel={activeFilter === 'all'}
                />
              ))}
            </div>
          ) : null}

          {hasMoreRails && discoverQuery.isError && railOffset > 0 ? (
            <QueryErrorBanner
              error={discoverQuery.error}
              fallbackMessage="Failed to load more rails."
              onRetry={() => void discoverQuery.refetch()}
            />
          ) : null}

          {hasMoreRails ? (
            <div className="flex justify-center pt-2">
              <button
                type="button"
                disabled={discoverQuery.isFetching}
                onClick={() => {
                  if (discoverQuery.isError && railOffset > 0) {
                    void discoverQuery.refetch();
                    return;
                  }
                  setRailPaging((current) => ({
                    filter: activeFilter,
                    offset: (current.filter === activeFilter ? current.offset : 0) + RAIL_BATCH_SIZE,
                  }));
                }}
                className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#141c2f] px-5 py-2.5 text-sm font-medium text-slate-100 transition hover:border-sky-400/50 hover:bg-[#1c263f] disabled:opacity-50"
              >
                {discoverQuery.isFetching ? (
                  <Loader2 className="h-4 w-4 animate-spin text-sky-400" aria-hidden="true" />
                ) : null}
                {discoverQuery.isError && railOffset > 0 ? 'Retry loading more' : 'Load more'}
              </button>
            </div>
          ) : null}
        </div>
      )}
    </div>
  );
}
