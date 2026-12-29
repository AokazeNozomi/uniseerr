import { ArrowRight, ChevronLeft, ChevronRight, Compass, Loader2, Puzzle } from 'lucide-react';
import { useRef } from 'react';
import { Link } from 'react-router-dom';
import {
  mediaItemKey,
  type DiscoverFilter,
  type DiscoverRail,
  type MediaItem,
} from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { MediaCard } from '../../core/ui/MediaCard';
import { PosterRailSkeleton } from '../../core/ui/PosterSkeleton';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';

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

export function DiscoverRailsView({
  rails,
  fallbackItems,
  isLoading,
  isError,
  error,
  isFetchingNextPage,
  isFetchNextPageError,
  hasNextPage,
  effectiveAllowAdult,
  activeFilter,
  isAdmin,
  onSeeAll,
  onRetryInitial,
  onLoadMore,
}: {
  rails: DiscoverRail[];
  fallbackItems: MediaItem[];
  isLoading: boolean;
  isError: boolean;
  error: unknown;
  isFetchingNextPage: boolean;
  isFetchNextPageError: boolean;
  hasNextPage: boolean;
  effectiveAllowAdult: boolean;
  activeFilter: DiscoverFilter;
  isAdmin: boolean;
  onSeeAll: (rail: DiscoverRail) => void;
  onRetryInitial: () => void;
  onLoadMore: () => void;
}) {
  if (isLoading) {
    return (
      <div className="space-y-8">
        <PosterRailSkeleton />
        <PosterRailSkeleton />
      </div>
    );
  }

  if (isError && rails.length === 0 && fallbackItems.length === 0) {
    return (
      <QueryErrorBanner
        error={error}
        fallbackMessage="Provider request failed."
        onRetry={onRetryInitial}
      />
    );
  }

  if (rails.length === 0 && fallbackItems.length === 0 && !hasNextPage) {
    return (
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
    );
  }

  return (
    <div className="space-y-9">
      {rails.length === 0 && fallbackItems.length === 0 && hasNextPage ? (
        <p className="rounded-2xl border border-slate-800 bg-[#101625] px-4 py-6 text-center text-sm text-slate-400">
          No items in the first rails yet. Load more rails below to keep browsing.
        </p>
      ) : null}

      {rails.map((rail) => (
        <DiscoverRailSection
          key={rail.id}
          rail={rail}
          effectiveAllowAdult={effectiveAllowAdult}
          activeFilter={activeFilter}
          onSeeAll={rail.providerId ? onSeeAll : undefined}
        />
      ))}

      {rails.length === 0 && fallbackItems.length > 0 ? (
        <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
          {fallbackItems.map((item) => (
            <MediaCard
              key={mediaItemKey(item)}
              item={item}
              effectiveAllowAdult={effectiveAllowAdult}
              showSourceLabel
              showDomainLabel={activeFilter === 'all'}
            />
          ))}
        </div>
      ) : null}

      {isFetchNextPageError ? (
        <QueryErrorBanner
          error={error}
          fallbackMessage="Failed to load more rails."
          onRetry={onLoadMore}
        />
      ) : null}

      {hasNextPage ? (
        <div className="flex justify-center pt-2">
          <button
            type="button"
            disabled={isFetchingNextPage}
            onClick={onLoadMore}
            className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#141c2f] px-5 py-2.5 text-sm font-medium text-slate-100 transition hover:border-sky-400/50 hover:bg-[#1c263f] disabled:opacity-50"
          >
            {isFetchingNextPage ? (
              <Loader2 className="h-4 w-4 animate-spin text-sky-400" aria-hidden="true" />
            ) : null}
            {isFetchNextPageError ? 'Retry loading more' : 'Load more'}
          </button>
        </div>
      ) : null}
    </div>
  );
}
