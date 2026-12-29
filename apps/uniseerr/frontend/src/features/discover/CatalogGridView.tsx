import type { LucideIcon } from 'lucide-react';
import { mediaItemKey, type DiscoverFilter, type MediaItem } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { MediaCard } from '../../core/ui/MediaCard';
import { PosterSkeleton } from '../../core/ui/PosterSkeleton';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';

export function CatalogGridView({
  items,
  hasMore,
  page,
  isLoading,
  isError,
  error,
  isFetching,
  errorFallbackMessage,
  emptyIcon,
  emptyTitle,
  emptyDescription,
  effectiveAllowAdult,
  activeFilter,
  showSourceLabel,
  onRetry,
  onPageChange,
}: {
  items: MediaItem[];
  hasMore: boolean;
  page: number;
  isLoading: boolean;
  isError: boolean;
  error: unknown;
  isFetching: boolean;
  errorFallbackMessage: string;
  emptyIcon: LucideIcon;
  emptyTitle: string;
  emptyDescription: string;
  effectiveAllowAdult: boolean;
  activeFilter: DiscoverFilter;
  showSourceLabel: boolean;
  onRetry: () => void;
  onPageChange: (nextPage: number) => void;
}) {
  if (isLoading) {
    return (
      <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
        {Array.from({ length: 12 }, (_, index) => (
          <PosterSkeleton key={index} />
        ))}
      </div>
    );
  }

  if (isError) {
    return (
      <QueryErrorBanner
        error={error}
        fallbackMessage={errorFallbackMessage}
        onRetry={onRetry}
      />
    );
  }

  const showPagination = page > 1 || hasMore;

  return (
    <div className="space-y-6">
      {items.length === 0 ? (
        <EmptyState icon={emptyIcon} title={emptyTitle} description={emptyDescription} />
      ) : (
        <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-6">
          {items.map((item) => (
            <MediaCard
              key={mediaItemKey(item)}
              item={item}
              effectiveAllowAdult={effectiveAllowAdult}
              showSourceLabel={showSourceLabel}
              showDomainLabel={activeFilter === 'all'}
            />
          ))}
        </div>
      )}

      {showPagination ? (
        <div className="flex items-center justify-center gap-3">
          <button
            type="button"
            disabled={page <= 1 || isFetching}
            onClick={() => onPageChange(page - 1)}
            className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
          >
            Previous
          </button>
          <span className="text-xs text-slate-400">Page {page}</span>
          <button
            type="button"
            disabled={!hasMore || isFetching}
            onClick={() => onPageChange(page + 1)}
            className="rounded-xl border border-slate-700 bg-[#141c2f] px-4 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-40"
          >
            Next
          </button>
        </div>
      ) : null}
    </div>
  );
}
