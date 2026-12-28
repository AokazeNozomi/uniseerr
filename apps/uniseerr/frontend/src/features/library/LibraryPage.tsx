import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  BookOpen,
  ExternalLink,
  Film,
  Headphones,
  Images,
  Languages,
  Library,
  RefreshCw,
  Search,
  Sparkles,
  Subtitles,
  Tv,
  X,
} from 'lucide-react';
import { useMemo, useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import { getLibrary } from '../../core/api/extensions';
import {
  DISCOVER_FILTERS,
  mediaDomainLabel,
  safeCoverUrl,
  safeExternalUrl,
  type DiscoverFilter,
  type LibraryItem,
  type LibrarySort,
  type MediaDomain,
  type ServiceInstance,
} from '../../core/api/types';
import { useDebouncedValue } from '../../core/hooks/useDebouncedValue';
import { Badge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { PosterSkeleton } from '../../core/ui/PosterSkeleton';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { SearchableSelect, type SearchableSelectOption } from '../../core/ui/SearchableSelect';
import { useToast } from '../../core/ui/ToastProvider';
import { ExtrasModal } from './ExtrasModal';

const PAGE_SIZE = 100;

const SORT_OPTIONS: readonly { value: LibrarySort; label: string }[] = [
  { value: 'recent', label: 'Recently Added' },
  { value: 'title_asc', label: 'Title A–Z' },
  { value: 'title_desc', label: 'Title Z–A' },
];

function DomainFallbackIcon({ mediaType }: { mediaType: MediaDomain }) {
  switch (mediaType) {
    case 'movie':
      return <Film className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'tv':
      return <Tv className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'anime':
      return <Sparkles className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'manga':
      return <BookOpen className="h-8 w-8 text-slate-500" aria-hidden="true" />;
    case 'audio':
      return <Headphones className="h-8 w-8 text-slate-500" aria-hidden="true" />;
  }
}

function formatDate(raw?: string): string | null {
  if (!raw) {
    return null;
  }
  const parsed = new Date(raw);
  if (Number.isNaN(parsed.getTime())) {
    return null;
  }
  return parsed.toLocaleDateString(undefined, { dateStyle: 'medium' });
}

function getSafeLinks(item: LibraryItem) {
  return (item.mediaServerLinks ?? [])
    .map((link) => ({ ...link, safeUrl: safeExternalUrl(link.url) }))
    .filter((link): link is typeof link & { safeUrl: string } => Boolean(link.safeUrl));
}

function LibraryPosterArtwork({
  item,
  className = '',
}: {
  item: LibraryItem;
  className?: string;
}) {
  const [imageFailed, setImageFailed] = useState(false);
  const coverSrc = safeCoverUrl(item);
  const isAudio = item.mediaType === 'audio';

  if (imageFailed) {
    return (
      <div
        className={`flex h-full w-full flex-col items-center justify-center gap-2 bg-gradient-to-br from-slate-800/90 via-[#141c2f] to-[#0b0f19] p-4 text-center ${className}`}
      >
        <DomainFallbackIcon mediaType={item.mediaType} />
        <span className="line-clamp-3 text-xs font-medium text-slate-400">{item.title}</span>
      </div>
    );
  }

  if (isAudio) {
    return (
      <>
        <img
          src={coverSrc}
          alt=""
          aria-hidden="true"
          loading="lazy"
          className="h-full w-full scale-110 object-cover opacity-55 blur-xl"
        />
        <div className="absolute inset-0 bg-[#0b0f19]/45" />
        <div className="absolute inset-0 flex items-center justify-center p-3">
          <img
            src={coverSrc}
            alt={item.title}
            loading="lazy"
            onError={() => setImageFailed(true)}
            className="aspect-square w-full rounded-lg object-cover shadow-xl transition duration-300 group-hover:scale-[1.03]"
          />
        </div>
      </>
    );
  }

  return (
    <img
      src={coverSrc}
      alt={item.title}
      loading="lazy"
      onError={() => setImageFailed(true)}
      className={`h-full w-full object-cover transition duration-300 group-hover:scale-[1.03] ${className}`}
    />
  );
}

export function LibraryPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [filter, setFilter] = useState<DiscoverFilter>('all');
  const [sort, setSort] = useState<LibrarySort>('recent');
  const [instanceId, setInstanceId] = useState('');
  const [searchInput, setSearchInput] = useState('');
  const debouncedSearch = useDebouncedValue(searchInput, 150);
  const [offset, setOffset] = useState(0);
  const [selectedItem, setSelectedItem] = useState<LibraryItem | null>(null);
  const [extrasItem, setExtrasItem] = useState<LibraryItem | null>(null);

  const libraryQuery = useQuery({
    queryKey: ['library', filter, sort, instanceId, debouncedSearch, offset],
    queryFn: () =>
      getLibrary({
        mediaType: filter === 'all' ? undefined : filter,
        instanceId: instanceId || undefined,
        q: debouncedSearch || undefined,
        sort,
        limit: PAGE_SIZE,
        offset,
      }),
  });

  const instancesQuery = useQuery({
    queryKey: ['admin-instances'],
    enabled: isAdmin,
    retry: false,
    queryFn: () => apiFetch<{ items?: ServiceInstance[] }>('/api/v1/instances'),
  });

  const instanceOptions = useMemo<SearchableSelectOption[]>(() => {
    const raw = instancesQuery.data?.items;
    if (!Array.isArray(raw) || raw.length === 0) {
      return [];
    }
    return [
      { value: '', label: 'All Servers' },
      ...raw.map((instance) => ({
        value: instance.id,
        label: instance.name,
        description: instance.kind,
      })),
    ];
  }, [instancesQuery.data]);

  const syncMutation = useMutation({
    mutationFn: () => apiFetch('/api/v1/library/sync', { method: 'POST' }),
    onSuccess: async () => {
      pushToast('Library sync triggered', 'success');
      await queryClient.invalidateQueries({ queryKey: ['library'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Sync failed', 'error');
    },
  });

  const itemActionMutation = useMutation({
    mutationFn: ({
      id,
      endpoint,
      body,
    }: {
      id: string;
      endpoint: 'hydrate' | 'subtitles' | 'lrc';
      body?: Record<string, unknown>;
    }) =>
      apiFetch(`/api/v1/library/${encodeURIComponent(id)}/${endpoint}`, {
        method: 'POST',
        body: body ? JSON.stringify(body) : undefined,
      }),
    onSuccess: async (_data, variables) => {
      const toastLabel =
        variables.endpoint === 'hydrate'
          ? 'Metadata refresh queued'
          : variables.endpoint === 'subtitles'
            ? 'Subtitle generation queued'
            : 'LRC mode updated';
      pushToast(toastLabel, 'success');
      await queryClient.invalidateQueries({ queryKey: ['library'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Action failed', 'error');
    },
  });

  const items = libraryQuery.data?.items ?? [];
  const total = libraryQuery.data?.total ?? items.length;
  const hasMore = libraryQuery.data?.hasMore ?? false;
  const rangeStart = total === 0 || items.length === 0 ? 0 : offset + 1;
  const rangeEnd = items.length === 0 ? 0 : offset + items.length;
  const hasActiveFilters =
    filter !== 'all' || instanceId.length > 0 || debouncedSearch.trim().length > 0;

  const activeSelectedItem = useMemo(() => {
    if (!selectedItem) {
      return null;
    }
    return items.find((entry) => entry.id === selectedItem.id) ?? selectedItem;
  }, [items, selectedItem]);

  const paginationControls = (
    <div className="flex flex-wrap items-center justify-between gap-3 rounded-xl border border-slate-800/90 bg-[#141c2f] px-4 py-3 text-sm text-slate-300">
      <span>
        Showing {rangeStart}–{rangeEnd} of {total}
      </span>
      <div className="flex gap-2">
        <button
          type="button"
          disabled={offset === 0 || libraryQuery.isFetching}
          onClick={() => setOffset((prev) => Math.max(0, prev - PAGE_SIZE))}
          className="rounded-lg border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:cursor-not-allowed disabled:opacity-50"
        >
          Previous
        </button>
        <button
          type="button"
          disabled={!hasMore || libraryQuery.isFetching}
          onClick={() => setOffset((prev) => prev + PAGE_SIZE)}
          className="rounded-lg border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:cursor-not-allowed disabled:opacity-50"
        >
          Next
        </button>
      </div>
    </div>
  );

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <h1 className="text-2xl font-bold tracking-tight text-white">Library</h1>

        {isAdmin ? (
          <button
            type="button"
            disabled={syncMutation.isPending}
            onClick={() => syncMutation.mutate()}
            className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-sky-500 disabled:opacity-60"
          >
            <RefreshCw
              className={`h-4 w-4 ${syncMutation.isPending ? 'animate-spin' : ''}`}
              aria-hidden="true"
            />
            Sync Library
          </button>
        ) : null}
      </div>

      <div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
        <div className="scrollbar-thin flex gap-2 overflow-x-auto pb-1">
          {DISCOVER_FILTERS.map((entry) => (
            <button
              key={entry.value}
              type="button"
              onClick={() => {
                setFilter(entry.value);
                setOffset(0);
              }}
              className={`shrink-0 rounded-full px-4 py-1.5 text-sm font-medium transition ${
                filter === entry.value
                  ? 'bg-sky-600 text-white'
                  : 'border border-slate-700/70 bg-[#141c2f] text-slate-300 hover:text-white'
              }`}
            >
              {entry.label}
            </button>
          ))}
        </div>

        <div className="flex flex-wrap items-center gap-2.5">
          <div className="relative min-w-[200px] flex-1 sm:flex-initial">
            <Search
              className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500"
              aria-hidden="true"
            />
            <input
              type="search"
              value={searchInput}
              onChange={(event) => {
                setSearchInput(event.target.value);
                setOffset(0);
              }}
              placeholder="Search library…"
              aria-label="Search library"
              className="w-full rounded-xl border border-slate-700 bg-[#141c2f] py-2 pr-8 pl-9 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
            {searchInput ? (
              <button
                type="button"
                onClick={() => {
                  setSearchInput('');
                  setOffset(0);
                }}
                aria-label="Clear library search"
                className="absolute top-1/2 right-2 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
              >
                <X className="h-3.5 w-3.5" aria-hidden="true" />
              </button>
            ) : null}
          </div>

          <select
            aria-label="Sort library"
            value={sort}
            onChange={(event) => {
              setSort(event.target.value as LibrarySort);
              setOffset(0);
            }}
            className="rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          >
            {SORT_OPTIONS.map((option) => (
              <option key={option.value} value={option.value}>
                {option.label}
              </option>
            ))}
          </select>

          {instanceOptions.length > 0 ? (
            <div className="w-44">
              <SearchableSelect
                options={instanceOptions}
                value={instanceId}
                onChange={(nextValue) => {
                  setInstanceId(nextValue);
                  setOffset(0);
                }}
                placeholder="All Servers"
                searchPlaceholder="Filter servers…"
                ariaLabel="Server filter"
                compact
                clearable={Boolean(instanceId)}
                clearLabel="Clear server filter"
                dropdownAlign="right"
              />
            </div>
          ) : null}
        </div>
      </div>

      {libraryQuery.isLoading ? (
        <div
          className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6"
          aria-busy="true"
          aria-label="Loading library"
        >
          {Array.from({ length: 12 }, (_, index) => (
            <PosterSkeleton key={index} />
          ))}
        </div>
      ) : libraryQuery.isError ? (
        <QueryErrorBanner
          error={libraryQuery.error}
          fallbackMessage="Unable to load library."
          onRetry={() => void libraryQuery.refetch()}
        />
      ) : items.length === 0 && offset === 0 ? (
        hasActiveFilters ? (
          <EmptyState
            icon={Library}
            title="No matching library items"
            description="Try a different search query, server, or domain filter."
            action={
              <button
                type="button"
                onClick={() => {
                  setFilter('all');
                  setInstanceId('');
                  setSearchInput('');
                  setOffset(0);
                }}
                className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
              >
                Clear filters
              </button>
            }
          />
        ) : (
          <EmptyState
            icon={Library}
            title="No synced library items"
            description={
              isAdmin
                ? 'Connect your media servers and fulfillment instances, then click Sync Library.'
                : 'Ask an administrator to connect media servers and sync the library.'
            }
          />
        )
      ) : items.length === 0 ? (
        <>
          <EmptyState
            icon={Library}
            title="No items on this page"
            description="The library may have changed. Return to the previous page to continue browsing."
          />
          {paginationControls}
        </>
      ) : (
        <>
          <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5 xl:grid-cols-6">
            {items.map((item) => {
              const showAdultBadge = auth.effectiveAllowAdult && item.isAdult === true;
              const safeLinks = getSafeLinks(item);
              const primaryLink = safeLinks[0];

              return (
                <article key={item.id} className="group flex flex-col">
                  <div className="relative aspect-[2/3] w-full overflow-hidden rounded-xl border border-slate-800/90 bg-[#141c2f] transition duration-200 group-hover:border-sky-400/60 group-hover:shadow-lg group-hover:shadow-sky-950/40">
                    <button
                      type="button"
                      onClick={() => setSelectedItem(item)}
                      aria-label={`Open details for ${item.title}`}
                      className="block h-full w-full text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-sky-400"
                    >
                      <LibraryPosterArtwork item={item} />
                    </button>

                    {showAdultBadge ? (
                      <span className="pointer-events-none absolute top-2 left-2 rounded-md border border-rose-400/40 bg-rose-950/85 px-1.5 py-0.5 text-[10px] font-bold tracking-wide text-rose-100 backdrop-blur-sm">
                        18+
                      </span>
                    ) : null}

                    {primaryLink ? (
                      <a
                        href={primaryLink.safeUrl}
                        target="_blank"
                        rel="noreferrer noopener"
                        onClick={(event) => event.stopPropagation()}
                        className="absolute inset-x-2 bottom-2 inline-flex items-center justify-center gap-1.5 rounded-lg bg-sky-600/95 px-2.5 py-1.5 text-[11px] font-semibold text-white opacity-0 shadow-lg backdrop-blur-sm transition hover:bg-sky-500 focus:opacity-100 focus:outline-none focus-visible:ring-2 focus-visible:ring-white group-hover:opacity-100"
                      >
                        <ExternalLink className="h-3.5 w-3.5 shrink-0" aria-hidden="true" />
                        <span className="truncate">Open in Media Server</span>
                      </a>
                    ) : null}
                  </div>

                  <button
                    type="button"
                    onClick={() => setSelectedItem(item)}
                    className="mt-2 min-w-0 space-y-0.5 px-0.5 text-left focus:outline-none focus-visible:underline"
                  >
                    <p className="line-clamp-2 text-sm leading-snug font-medium text-slate-100 transition group-hover:text-white">
                      {item.title}
                    </p>
                    <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-xs text-slate-400">
                      <span>{mediaDomainLabel(item.mediaType)}</span>
                      {item.sourceInstanceName ? (
                        <span className="truncate text-sky-300/90">{item.sourceInstanceName}</span>
                      ) : null}
                    </div>
                  </button>
                </article>
              );
            })}
          </div>

          {paginationControls}
        </>
      )}

      <ModalDialog
        open={activeSelectedItem !== null}
        title={activeSelectedItem?.title ?? 'Library Item'}
        onClose={() => setSelectedItem(null)}
        maxWidthClass="max-w-2xl"
      >
        {activeSelectedItem ? (
          <LibraryDetailContent
            item={activeSelectedItem}
            effectiveAllowAdult={auth.effectiveAllowAdult}
            actionPending={itemActionMutation.isPending}
            onAction={(endpoint, body) =>
              itemActionMutation.mutate({ id: activeSelectedItem.id, endpoint, body })
            }
            onOpenExtras={() => setExtrasItem(activeSelectedItem)}
          />
        ) : null}
      </ModalDialog>

      <ExtrasModal item={extrasItem} onClose={() => setExtrasItem(null)} />
    </div>
  );
}

function LibraryDetailContent({
  item,
  effectiveAllowAdult,
  actionPending,
  onAction,
  onOpenExtras,
}: {
  item: LibraryItem;
  effectiveAllowAdult: boolean;
  actionPending: boolean;
  onAction: (endpoint: 'hydrate' | 'subtitles' | 'lrc', body?: Record<string, unknown>) => void;
  onOpenExtras: () => void;
}) {
  const capabilities = item.capabilities ?? {};
  const showAdultBadge = effectiveAllowAdult && item.isAdult === true;
  const nextLrcMode = item.lrcMode === 'bilingual' ? 'en-only' : 'bilingual';
  const safeLinks = getSafeLinks(item);
  const primaryLink = safeLinks[0];
  const secondaryLinks = safeLinks.slice(1);
  const addedLabel = formatDate(item.addedAt);

  return (
    <div className="flex flex-col gap-6 sm:flex-row">
      <div className="group relative aspect-[2/3] w-40 shrink-0 self-center overflow-hidden rounded-xl border border-slate-700/80 bg-[#0b0f19] sm:self-start">
        <LibraryPosterArtwork item={item} />
      </div>

      <div className="min-w-0 flex-1 space-y-5">
        <div className="space-y-2">
          <div className="flex flex-wrap items-center gap-1.5">
            <Badge tone="neutral">{mediaDomainLabel(item.mediaType)}</Badge>
            {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
            {item.sourceInstanceName ? <Badge tone="sky">{item.sourceInstanceName}</Badge> : null}
            {item.lrcMode ? (
              <Badge tone="emerald">
                {item.lrcMode === 'bilingual' ? 'Bilingual LRC' : 'EN LRC'}
              </Badge>
            ) : null}
          </div>

          <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-slate-400">
            <span>{item.providerId.toUpperCase()}</span>
            {addedLabel ? <span>Added {addedLabel}</span> : null}
          </div>
        </div>

        {primaryLink ? (
          <div className="flex flex-wrap gap-2">
            <a
              href={primaryLink.safeUrl}
              target="_blank"
              rel="noreferrer noopener"
              className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-sky-500"
            >
              <ExternalLink className="h-4 w-4" aria-hidden="true" />
              Open in Media Server
            </a>
            {secondaryLinks.map((link) => (
              <a
                key={`${link.service}-${link.safeUrl}`}
                href={link.safeUrl}
                target="_blank"
                rel="noreferrer noopener"
                className="inline-flex items-center gap-1.5 rounded-xl border border-emerald-500/40 bg-emerald-500/15 px-3.5 py-2 text-xs font-semibold text-emerald-200 transition hover:bg-emerald-500/25"
              >
                <ExternalLink className="h-3.5 w-3.5" aria-hidden="true" />
                {link.label}
              </a>
            ))}
          </div>
        ) : null}

        {capabilities.hydrate ||
        capabilities.generateSubtitles ||
        capabilities.lrcToggle ||
        capabilities.extrasGallery ? (
          <div className="flex flex-wrap gap-2 border-t border-slate-800 pt-4">
            {capabilities.extrasGallery ? (
              <button
                type="button"
                onClick={onOpenExtras}
                className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800"
              >
                <Images className="h-3.5 w-3.5 text-sky-300" aria-hidden="true" />
                Extras
              </button>
            ) : null}

            {capabilities.hydrate ? (
              <button
                type="button"
                disabled={actionPending}
                onClick={() => onAction('hydrate')}
                className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
              >
                <RefreshCw className="h-3.5 w-3.5 text-sky-300" aria-hidden="true" />
                Refresh Metadata
              </button>
            ) : null}

            {capabilities.generateSubtitles ? (
              <button
                type="button"
                disabled={actionPending}
                onClick={() => onAction('subtitles')}
                className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
              >
                <Subtitles className="h-3.5 w-3.5 text-sky-300" aria-hidden="true" />
                Generate Subs
              </button>
            ) : null}

            {capabilities.lrcToggle ? (
              <button
                type="button"
                disabled={actionPending}
                onClick={() => onAction('lrc', { lrcMode: nextLrcMode })}
                className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
              >
                <Languages className="h-3.5 w-3.5 text-emerald-300" aria-hidden="true" />
                {item.lrcMode === 'bilingual' ? 'Switch to EN LRC' : 'Switch to Bilingual LRC'}
              </button>
            ) : null}
          </div>
        ) : null}
      </div>
    </div>
  );
}
