import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  AlertTriangle,
  Droplets,
  ExternalLink,
  Images,
  Languages,
  Library,
  Loader2,
  RefreshCw,
  Subtitles,
} from 'lucide-react';
import { useState } from 'react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  DISCOVER_FILTERS,
  mediaDomainLabel,
  safeCoverUrl,
  safeExternalUrl,
  type DiscoverFilter,
  type LibraryItem,
} from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { useToast } from '../../core/ui/ToastProvider';
import { ExtrasModal } from './ExtrasModal';

export function LibraryPage() {
  const auth = useAuth();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [filter, setFilter] = useState<DiscoverFilter>('all');
  const [extrasItem, setExtrasItem] = useState<LibraryItem | null>(null);

  const libraryQuery = useQuery({
    queryKey: ['library', filter],
    queryFn: () => {
      const query = filter === 'all' ? '' : `?mediaType=${encodeURIComponent(filter)}`;
      return apiFetch<{ items: LibraryItem[] }>(`/api/v1/library${query}`);
    },
  });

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
      pushToast(`Action "${variables.endpoint}" queued`, 'success');
      await queryClient.invalidateQueries({ queryKey: ['library'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Fulfillment action failed', 'error');
    },
  });

  const isAdmin = auth.user?.role === 'admin';
  const items = libraryQuery.data?.items ?? [];

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-2xl font-bold tracking-tight text-white">Library</h1>
          <p className="mt-1 text-sm text-slate-400">
            Unified ownership view proxied over APIs from Jellyfin, Komga, Shoko, Inkarr, and Phonarr.
          </p>
        </div>

        {isAdmin ? (
          <button
            type="button"
            disabled={syncMutation.isPending}
            onClick={() => syncMutation.mutate()}
            className="inline-flex items-center gap-2 rounded-xl bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-60"
          >
            <RefreshCw className={`h-4 w-4 ${syncMutation.isPending ? 'animate-spin' : ''}`} />
            Sync Library
          </button>
        ) : null}
      </div>

      <div className="scrollbar-thin flex gap-2 overflow-x-auto pb-1">
        {DISCOVER_FILTERS.map((entry) => (
          <button
            key={entry.value}
            type="button"
            onClick={() => setFilter(entry.value)}
            className={`shrink-0 rounded-full px-4 py-1.5 text-sm font-medium transition ${
              filter === entry.value
                ? 'bg-indigo-600 text-white'
                : 'border border-slate-700/70 bg-[#141c2f] text-slate-300 hover:text-white'
            }`}
          >
            {entry.label}
          </button>
        ))}
      </div>

      {libraryQuery.isLoading ? (
        <div className="flex items-center justify-center py-16 text-slate-400">
          <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
          Loading library…
        </div>
      ) : libraryQuery.isError ? (
        <div
          role="alert"
          className="flex flex-col items-center gap-3 rounded-2xl border border-rose-500/40 bg-rose-950/30 p-8 text-center"
        >
          <AlertTriangle className="h-8 w-8 text-rose-400" />
          <p className="text-sm text-rose-100">
            {libraryQuery.error instanceof ApiError
              ? libraryQuery.error.message
              : 'Unable to load library.'}
          </p>
          <button
            type="button"
            onClick={() => void libraryQuery.refetch()}
            className="rounded-xl bg-indigo-600 px-4 py-2 text-xs font-semibold text-white hover:bg-indigo-500"
          >
            Retry
          </button>
        </div>
      ) : items.length === 0 ? (
        <EmptyState
          icon={Library}
          title="No synced library items"
          description={
            isAdmin
              ? 'Connect your media servers and fulfillment instances, then click Sync Library.'
              : 'Ask an administrator to connect media servers and sync the library.'
          }
        />
      ) : (
        <div className="grid gap-4 md:grid-cols-2">
          {items.map((item) => {
            const capabilities = item.capabilities ?? {};
            const showAdultBadge = auth.effectiveAllowAdult && item.isAdult === true;
            const nextLrcMode = item.lrcMode === 'bilingual' ? 'en' : 'bilingual';
            const links = (item.mediaServerLinks ?? [])
              .map((link) => ({ ...link, safeUrl: safeExternalUrl(link.url) }))
              .filter((link): link is typeof link & { safeUrl: string } => Boolean(link.safeUrl));

            return (
              <div
                key={item.id}
                className="flex gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4"
              >
                <img
                  src={safeCoverUrl(item)}
                  alt={item.title}
                  onError={(event) => {
                    event.currentTarget.style.visibility = 'hidden';
                  }}
                  className="h-32 w-22 shrink-0 rounded-xl border border-slate-800 bg-slate-900 object-cover"
                />

                <div className="flex min-w-0 flex-1 flex-col justify-between gap-3">
                  <div className="space-y-1.5">
                    <div className="flex flex-wrap items-center gap-1.5">
                      <Badge tone="neutral">{mediaDomainLabel(item.mediaType)}</Badge>
                      {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
                      {item.sourceInstanceName ? (
                        <Badge tone="indigo">{item.sourceInstanceName}</Badge>
                      ) : null}
                    </div>
                    <h2 className="line-clamp-2 text-sm font-semibold text-white">{item.title}</h2>
                  </div>

                  <div className="flex flex-wrap gap-1.5">
                    {capabilities.hydrate ? (
                      <button
                        type="button"
                        disabled={itemActionMutation.isPending}
                        onClick={() => itemActionMutation.mutate({ id: item.id, endpoint: 'hydrate' })}
                        className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900/70 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-800"
                      >
                        <Droplets className="h-3.5 w-3.5 text-sky-300" />
                        Hydrate
                      </button>
                    ) : null}
                    {capabilities.generateSubtitles ? (
                      <button
                        type="button"
                        disabled={itemActionMutation.isPending}
                        onClick={() => itemActionMutation.mutate({ id: item.id, endpoint: 'subtitles' })}
                        className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900/70 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-800"
                      >
                        <Subtitles className="h-3.5 w-3.5 text-indigo-300" />
                        Generate Subs
                      </button>
                    ) : null}
                    {capabilities.lrcToggle ? (
                      <button
                        type="button"
                        disabled={itemActionMutation.isPending}
                        onClick={() =>
                          itemActionMutation.mutate({
                            id: item.id,
                            endpoint: 'lrc',
                            body: { mode: nextLrcMode },
                          })
                        }
                        className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900/70 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-800"
                      >
                        <Languages className="h-3.5 w-3.5 text-emerald-300" />
                        {item.lrcMode === 'bilingual' ? 'Switch to EN LRC' : 'Switch to Bilingual LRC'}
                      </button>
                    ) : null}
                    {capabilities.extrasGallery ? (
                      <button
                        type="button"
                        onClick={() => setExtrasItem(item)}
                        className="inline-flex items-center gap-1 rounded-lg border border-slate-700 bg-slate-900/70 px-2.5 py-1 text-xs text-slate-200 hover:bg-slate-800"
                      >
                        <Images className="h-3.5 w-3.5 text-violet-300" />
                        Extras Gallery
                      </button>
                    ) : null}
                    {links.map((link) => (
                      <a
                        key={`${link.service}-${link.safeUrl}`}
                        href={link.safeUrl}
                        target="_blank"
                        rel="noreferrer noopener"
                        className="inline-flex items-center gap-1 rounded-lg border border-emerald-500/40 bg-emerald-500/15 px-2.5 py-1 text-xs text-emerald-200 hover:bg-emerald-500/25"
                      >
                        <ExternalLink className="h-3.5 w-3.5" />
                        {link.label}
                      </a>
                    ))}
                  </div>
                </div>
              </div>
            );
          })}
        </div>
      )}

      <ExtrasModal item={extrasItem} onClose={() => setExtrasItem(null)} />
    </div>
  );
}
