import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Ban, Search, Trash2 } from 'lucide-react';
import { useState } from 'react';
import { Link } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import { ConfirmDialog, useDebouncedValue, useToast } from '@uniseerr/arr-ui/primitives';
import {
  listBlocklistItems,
  removeBlocklistItem,
  type BlocklistItem,
} from '../../core/api/blocklist';
import { invalidateBlocklistMutation } from '../../core/api/invalidate';
import { queryKeys } from '../../core/api/queryKeys';
import {
  buildMediaDetailPath,
  DEFAULT_LIST_PAGE_LIMIT,
  mediaDomainLabel,
} from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { PaginationBar } from '../../core/ui/PaginationBar';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';

export function BlocklistSection() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [searchInput, setSearchInput] = useState('');
  const [page, setPage] = useState(1);
  const debouncedSearch = useDebouncedValue(searchInput, 150);
  const [removeTarget, setRemoveTarget] = useState<BlocklistItem | null>(null);

  const isAdmin = auth.user?.role === 'admin';
  const limit = DEFAULT_LIST_PAGE_LIMIT;
  const offset = (page - 1) * limit;

  const blocklistQuery = useQuery({
    queryKey: queryKeys.adminBlocklist(debouncedSearch, limit, offset),
    queryFn: ({ signal }) =>
      listBlocklistItems({ query: debouncedSearch, limit, offset }, signal),
  });

  const removeMutation = useMutation({
    mutationFn: (item: BlocklistItem) => removeBlocklistItem(item),
    onSuccess: async () => {
      pushToast('Removed from blocklist', 'success');
      setRemoveTarget(null);
      await invalidateBlocklistMutation(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to remove blocklist entry',
        'error',
      );
    },
  });

  const items = blocklistQuery.data?.items ?? [];
  const total = blocklistQuery.data?.total ?? items.length;
  const hasMore = Boolean(blocklistQuery.data?.hasMore);

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 className="text-base font-semibold text-white">Title Blocklist</h2>
          <p className="mt-0.5 text-xs text-slate-400">
            Blocked titles cannot be requested and are excluded from discovery results.
          </p>
        </div>

        <div className="relative w-full max-w-xs">
          <Search
            className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-slate-500"
            aria-hidden="true"
          />
          <input
            type="search"
            aria-label="Search blocklist"
            value={searchInput}
            onChange={(event) => {
              setSearchInput(event.target.value);
              setPage(1);
            }}
            placeholder="Search titles or reasons…"
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] py-2 pl-9 pr-3 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
        </div>
      </div>

      {blocklistQuery.isLoading ? (
        <LoadingState label="Loading blocklist…" />
      ) : blocklistQuery.isError ? (
        <QueryErrorBanner
          error={blocklistQuery.error}
          fallbackMessage="Unable to load blocklist."
          onRetry={() => void blocklistQuery.refetch()}
        />
      ) : items.length === 0 && offset === 0 ? (
        <EmptyState
          icon={Ban}
          title={debouncedSearch.trim() ? 'No matching blocklisted titles' : 'Blocklist is empty'}
          description={
            debouncedSearch.trim()
              ? 'Try clearing or adjusting your search query.'
              : 'Titles added to the blocklist from detail pages will appear here.'
          }
        />
      ) : (
        <div className="space-y-4">
          {items.length > 0 ? (
            <div className="space-y-2.5">
              {items.map((item) => {
                const mediaPath = buildMediaDetailPath(item);
                const key = `${item.mediaType}:${item.providerId}:${item.externalId}`;
                return (
                  <div
                    key={key}
                    className="flex flex-wrap items-center justify-between gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] px-4 py-3.5"
                  >
                    <div className="min-w-0 flex-1 space-y-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <Link
                          to={mediaPath}
                          className="truncate font-semibold text-white transition hover:text-sky-300"
                        >
                          {item.title}
                        </Link>
                        <Badge tone="sky">{mediaDomainLabel(item.mediaType)}</Badge>
                        {auth.effectiveAllowAdult && item.isAdult ? (
                          <Badge tone="rose">18+</Badge>
                        ) : null}
                      </div>
                      <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-slate-400">
                        <span className="font-mono text-slate-500">
                          {item.providerId}:{item.externalId}
                        </span>
                        {item.reason ? <span>Reason: {item.reason}</span> : null}
                        {item.blockedByUsername ? (
                          <span>Blocked by {item.blockedByUsername}</span>
                        ) : null}
                      </div>
                    </div>

                    {isAdmin ? (
                      <button
                        type="button"
                        aria-label={`Remove ${item.title}`}
                        onClick={() => setRemoveTarget(item)}
                        className="inline-flex items-center gap-1.5 rounded-xl border border-rose-500/30 bg-rose-500/10 px-3 py-1.5 text-xs font-semibold text-rose-200 transition hover:bg-rose-500/20"
                      >
                        <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
                        Remove
                      </button>
                    ) : null}
                  </div>
                );
              })}
            </div>
          ) : (
            <EmptyState
              icon={Ban}
              title="No entries on this page"
              description="Use Previous to return to an earlier page."
            />
          )}

          <PaginationBar
            offset={offset}
            limit={limit}
            total={total}
            itemCount={items.length}
            hasMore={hasMore}
            isFetching={blocklistQuery.isFetching}
            onPageChange={setPage}
          />
        </div>
      )}

      <ConfirmDialog
        open={removeTarget !== null}
        title="Remove from Blocklist"
        description={
          <>
            Allow requests and discovery for{' '}
            <strong className="text-white">{removeTarget?.title}</strong> again?
          </>
        }
        confirmLabel="Remove"
        busy={removeMutation.isPending}
        onCancel={() => setRemoveTarget(null)}
        onConfirm={() => {
          if (removeTarget) {
            removeMutation.mutate(removeTarget);
          }
        }}
      />
    </div>
  );
}
