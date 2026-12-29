import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useEffect, useMemo, useRef, useState, type FormEvent } from 'react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import {
  ChevronLeft,
  ChevronRight,
  Compass,
  LayoutGrid,
  List,
  Plus,
  Puzzle,
  RefreshCw,
  Search,
  X,
} from 'lucide-react';
import { arrRequestJson, type ArrAuthStatus } from './api';
import {
  BrowseDetailModal,
  isAdultContentRating,
  type ArrCatalogDetail,
  type ArrCatalogItem,
} from './BrowseDetailModal';
import { isSafeHttpOrRelativeUrl } from './http';
import { useBusyIds } from './primitives/hooks';
import {
  arrQueryKeys,
  buildLibraryKeys,
  buildQueuedKeys,
  formatActionError,
  useArrApi,
  useArrQueue,
  useArrRequests,
} from './queries';
import { SearchableSelect, type SearchableSelectOption } from './SearchableSelect';
import { useToast } from './Toast';
import { Badge, ErrorBanner } from './ui';

export type { ArrCatalogDetail, ArrCatalogItem };

export interface ArrCatalogProvider {
  id: string;
  name: string;
  enabled: boolean;
  ecosystem?: string | null;
}

export type BrowseAspect = 'portrait' | 'landscape';
export type BrowseSortMode = 'popular' | 'latest';
export type BrowseViewMode = 'grid' | 'table';

export interface ArrBrowseViewProps {
  appName: string;
  aspect?: BrowseAspect;
}

function itemMediaKey(item: Pick<ArrCatalogItem, 'providerId' | 'externalId'>): string {
  return `${item.providerId}:${item.externalId}`;
}

function resolveCoverUrl(coverRef?: string | null): string | null {
  if (!coverRef || !coverRef.trim()) return null;
  const trimmed = coverRef.trim();
  if (trimmed.startsWith('/') || trimmed.includes('://')) {
    return isSafeHttpOrRelativeUrl(trimmed) ? trimmed : null;
  }
  return `/api/v1/catalog/cover/${encodeURIComponent(trimmed)}`;
}

function selectDefaultProvider(providers: readonly ArrCatalogProvider[]): string {
  const downloadable = providers.find((provider) => provider.ecosystem !== 'metadata');
  return downloadable?.id ?? providers[0]?.id ?? '';
}

export function ArrBrowseView({ appName, aspect = 'portrait' }: ArrBrowseViewProps) {
  const api = useArrApi();
  const queryClient = useQueryClient();
  const navigate = useNavigate();
  const toast = useToast();
  const [searchParams, setSearchParams] = useSearchParams();
  const urlProvider = searchParams.get('provider') ?? '';

  const [sortMode, setSortMode] = useState<BrowseSortMode>('popular');
  const [viewMode, setViewMode] = useState<BrowseViewMode>('grid');
  const [searchInput, setSearchInput] = useState('');
  const [activeQuery, setActiveQuery] = useState('');
  const [page, setPage] = useState(1);
  const [needsTranslation, setNeedsTranslation] = useState(false);

  const [openModal, setOpenModal] = useState<{ item: ArrCatalogItem; sessionId: number } | null>(
    null,
  );
  const [modalError, setModalError] = useState<{ sessionId: number; message: string } | null>(
    null,
  );
  const modalCounterRef = useRef(0);
  const openModalSessionRef = useRef<number | null>(null);

  const { addBusyId, removeBusyId, isBusy } = useBusyIds();

  const providersQuery = useQuery({
    queryKey: arrQueryKeys.catalogProviders,
    queryFn: async ({ signal }) => {
      const status = await arrRequestJson<{ providers?: ArrCatalogProvider[] }>(
        '/api/v1/system/status',
        { signal },
      );
      return (status.providers ?? []).filter((provider) => provider.enabled);
    },
  });

  const providers = useMemo(() => providersQuery.data ?? [], [providersQuery.data]);

  const selectedProviderId = useMemo(() => {
    if (providers.length === 0) return '';
    if (urlProvider && providers.some((provider) => provider.id === urlProvider)) {
      return urlProvider;
    }
    return selectDefaultProvider(providers);
  }, [providers, urlProvider]);

  useEffect(() => {
    if (!providersQuery.isSuccess || !selectedProviderId || urlProvider === selectedProviderId) {
      return;
    }
    setSearchParams(
      (current) => {
        const next = new URLSearchParams(current);
        next.set('provider', selectedProviderId);
        return next;
      },
      { replace: true },
    );
  }, [providersQuery.isSuccess, selectedProviderId, setSearchParams, urlProvider]);

  const previousProviderRef = useRef<string>('');
  useEffect(() => {
    if (previousProviderRef.current && previousProviderRef.current !== selectedProviderId) {
      setPage(1);
      setNeedsTranslation(false);
    }
    previousProviderRef.current = selectedProviderId;
  }, [selectedProviderId]);

  const selectedProvider = providers.find((provider) => provider.id === selectedProviderId) ?? null;
  const isMetadataOnly = selectedProvider?.ecosystem === 'metadata';

  const libraryQuery = useQuery({
    queryKey: arrQueryKeys.library,
    queryFn: ({ signal }) => api.getLibrary!(signal),
    enabled: Boolean(api.getLibrary),
  });
  const queueQuery = useArrQueue();
  const requestsQuery = useArrRequests();

  const libraryKeys = useMemo(() => buildLibraryKeys(libraryQuery.data), [libraryQuery.data]);
  const queuedKeys = useMemo(
    () => buildQueuedKeys(queueQuery.data, requestsQuery.data),
    [queueQuery.data, requestsQuery.data],
  );

  const trimmedActiveQuery = activeQuery.trim();
  const itemsQuery = useQuery({
    queryKey: arrQueryKeys.catalogItems(selectedProviderId, sortMode, trimmedActiveQuery, page),
    enabled: Boolean(selectedProviderId),
    queryFn: async ({ signal }) => {
      const params = new URLSearchParams({
        providerId: selectedProviderId,
        page: String(page),
      });
      const endpoint = trimmedActiveQuery
        ? `/api/v1/catalog/search?${params.toString()}&query=${encodeURIComponent(trimmedActiveQuery)}`
        : `/api/v1/catalog/browse?${params.toString()}&sort=${encodeURIComponent(sortMode)}`;
      return arrRequestJson<{ items?: ArrCatalogItem[]; hasMore?: boolean }>(endpoint, {
        signal,
      });
    },
  });

  const items = itemsQuery.data?.items ?? [];
  const hasMore =
    typeof itemsQuery.data?.hasMore === 'boolean' ? itemsQuery.data.hasMore : undefined;

  const selectedItem = openModal?.item ?? null;
  const detailQuery = useQuery({
    queryKey: arrQueryKeys.catalogDetail(
      selectedItem?.providerId ?? '',
      selectedItem?.externalId ?? '',
    ),
    enabled: Boolean(selectedItem),
    queryFn: ({ signal }) =>
      arrRequestJson<ArrCatalogDetail>(
        `/api/v1/catalog/${encodeURIComponent(selectedItem!.providerId)}/${encodeURIComponent(selectedItem!.externalId)}`,
        { signal },
      ),
  });

  const getRequestedBy = () =>
    queryClient.getQueryData<ArrAuthStatus>(arrQueryKeys.authStatus)?.username ?? 'admin';

  const submitQueueMutation = useMutation({
    mutationFn: async ({
      item,
      translate,
    }: {
      item: ArrCatalogItem;
      translate: boolean;
      source: 'quick' | 'modal';
      sessionId?: number;
    }) => {
      const response = await arrRequestJson('/api/v1/requests', {
        method: 'POST',
        body: JSON.stringify({
          providerId: item.providerId,
          externalId: item.externalId,
          title: item.title,
          requestedBy: getRequestedBy(),
          translate,
          creators: item.creators ?? [],
          tags: item.tags ?? [],
          options: {
            isAdult: isAdultContentRating(item.contentRating),
          },
        }),
      });
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: arrQueryKeys.queue }),
        queryClient.invalidateQueries({ queryKey: arrQueryKeys.requests }),
      ]);
      return response;
    },
  });

  const providerOptions = useMemo<SearchableSelectOption[]>(() => {
    const downloadable = providers
      .filter((provider) => provider.ecosystem !== 'metadata')
      .map((provider) => ({
        value: provider.id,
        label: provider.name,
        group: 'Downloadable',
      }));
    const metadataOnly = providers
      .filter((provider) => provider.ecosystem === 'metadata')
      .map((provider) => ({
        value: provider.id,
        label: provider.name,
        group: 'Metadata Only',
      }));
    return [...downloadable, ...metadataOnly];
  }, [providers]);

  function isInLibrary(item: ArrCatalogItem): boolean {
    return libraryKeys.has(itemMediaKey(item));
  }

  function isQueued(item: ArrCatalogItem): boolean {
    return queuedKeys.has(itemMediaKey(item));
  }

  function handleCloseModal() {
    openModalSessionRef.current = null;
    setOpenModal(null);
    setModalError(null);
    setNeedsTranslation(false);
  }

  function handleSelectProvider(providerId: string) {
    setPage(1);
    setNeedsTranslation(false);
    setSearchParams(
      (current) => {
        const next = new URLSearchParams(current);
        next.set('provider', providerId);
        return next;
      },
      { replace: true },
    );
    handleCloseModal();
  }

  function handleSearchSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setPage(1);
    setActiveQuery(searchInput.trim());
  }

  function handleClearSearch() {
    setSearchInput('');
    setActiveQuery('');
    setPage(1);
  }

  async function handleQuickQueue(item: ArrCatalogItem) {
    const key = itemMediaKey(item);
    if (isBusy(key) || isMetadataOnly || isInLibrary(item) || isQueued(item)) return;
    addBusyId(key);
    try {
      await submitQueueMutation.mutateAsync({
        item,
        translate: needsTranslation,
        source: 'quick',
      });
      setNeedsTranslation(false);
      toast.success(`Queued "${item.title}".`);
    } catch (caught) {
      toast.error(formatActionError(caught, 'Failed to queue request.'));
    } finally {
      removeBusyId(key);
    }
  }

  function handleOpenItem(item: ArrCatalogItem) {
    modalCounterRef.current += 1;
    const sessionId = modalCounterRef.current;
    openModalSessionRef.current = sessionId;
    setModalError(null);
    setOpenModal({ item, sessionId });
  }

  async function handleDownload(target: ArrCatalogDetail) {
    if (!openModal) return;
    const sessionId = openModal.sessionId;
    setModalError(null);
    try {
      await submitQueueMutation.mutateAsync({
        item: target,
        translate: needsTranslation,
        source: 'modal',
        sessionId,
      });
      toast.success(`Queued "${target.title}" for download.`);
      if (openModalSessionRef.current === sessionId) {
        openModalSessionRef.current = null;
        setOpenModal(null);
        setModalError(null);
        setNeedsTranslation(false);
      }
    } catch (caught) {
      if (openModalSessionRef.current === sessionId) {
        setModalError({
          sessionId,
          message: formatActionError(caught, 'Failed to queue download request.'),
        });
      }
    }
  }

  const loadingProviders = providersQuery.isPending;
  const loadingItems = itemsQuery.isFetching;
  const browseError = providersQuery.error
    ? formatActionError(providersQuery.error, `Failed to load ${appName} extensions.`)
    : itemsQuery.error
      ? formatActionError(itemsQuery.error, 'Failed to load catalog items.')
      : null;

  const nextDisabled =
    itemsQuery.isPending ||
    itemsQuery.isFetching ||
    (hasMore === undefined ? items.length === 0 : !hasMore);

  const detail = detailQuery.data ?? null;
  const detailCoverUrl = detail ? resolveCoverUrl(detail.coverRef) : null;
  const activeModalError =
    openModal && modalError?.sessionId === openModal.sessionId
      ? modalError.message
      : detailQuery.error
        ? formatActionError(detailQuery.error, 'Failed to load item details.')
        : null;
  const modalRequesting = Boolean(
    openModal &&
      submitQueueMutation.isPending &&
      submitQueueMutation.variables?.source === 'modal' &&
      submitQueueMutation.variables.sessionId === openModal.sessionId,
  );

  const coverAspectClass = aspect === 'portrait' ? 'aspect-[2/3]' : 'aspect-[4/3]';
  const gridColumnsClass =
    aspect === 'portrait'
      ? 'grid-cols-2 gap-4 sm:grid-cols-3 lg:grid-cols-4 xl:grid-cols-5 2xl:grid-cols-6'
      : 'grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4';

  return (
    <div className="space-y-5">
      <div className="flex items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Browse</h1>
        <button
          type="button"
          onClick={() =>
            void (providers.length > 0 ? itemsQuery.refetch() : providersQuery.refetch())
          }
          disabled={loadingProviders || loadingItems}
          className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
        >
          <RefreshCw
            className={`h-3.5 w-3.5 ${loadingProviders || loadingItems ? 'animate-spin' : ''}`}
          />
          Refresh
        </button>
      </div>

      {browseError ? <ErrorBanner message={browseError} /> : null}

      {loadingProviders ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading extensions…
        </div>
      ) : providers.length === 0 ? (
        <div className="flex flex-col items-center justify-center rounded-xl border border-[#1F2638] bg-[#111520] px-6 py-14 text-center">
          <div className="flex h-12 w-12 items-center justify-center rounded-full bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)] ring-1 ring-[var(--arr-accent-ring)]">
            <Compass className="h-6 w-6" />
          </div>
          <h2 className="mt-4 text-base font-semibold text-white">No enabled extensions</h2>
          <p className="mt-1 max-w-md text-sm text-slate-400">
            Add a repository and approve an extension to browse catalogs in {appName}.
          </p>
          <button
            type="button"
            onClick={() => navigate('/extensions')}
            className="mt-5 inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)]"
          >
            <Puzzle className="h-4 w-4" />
            Open Extensions
          </button>
        </div>
      ) : (
        <>
          <form
            onSubmit={handleSearchSubmit}
            className="flex flex-col gap-3 rounded-xl border border-[#1F2638] bg-[#111520] p-3.5 lg:flex-row lg:items-center"
          >
            <SearchableSelect
              ariaLabel="Provider"
              options={providerOptions}
              value={selectedProviderId}
              onChange={handleSelectProvider}
              placeholder="Select extension…"
              searchPlaceholder="Search extensions…"
              emptyMessage="No matching extensions."
              className="w-full lg:w-60 lg:shrink-0"
            />

            <div className="flex items-center gap-1 rounded-lg border border-[#232B40] bg-[#0B0D14] p-0.5 text-xs lg:shrink-0">
              {(['popular', 'latest'] as const).map((mode) => (
                <button
                  key={mode}
                  type="button"
                  aria-pressed={sortMode === mode}
                  onClick={() => {
                    setSortMode(mode);
                    setActiveQuery('');
                    setPage(1);
                  }}
                  className={`rounded-md px-2.5 py-1.5 font-medium capitalize transition ${
                    sortMode === mode && !activeQuery
                      ? 'bg-[var(--arr-accent-btn-bg)] text-[var(--arr-accent-btn-fg)]'
                      : 'text-slate-400 hover:text-slate-200'
                  }`}
                >
                  {mode === 'popular' ? 'Popular' : 'Latest'}
                </button>
              ))}
            </div>

            <div className="relative flex-1">
              <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
              <input
                type="search"
                aria-label="Search catalog"
                value={searchInput}
                onChange={(event) => setSearchInput(event.target.value)}
                placeholder="Search titles, creators, or tags…"
                className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
              />
            </div>

            <div className="flex items-center gap-2 lg:shrink-0">
              <button
                type="submit"
                disabled={loadingItems}
                className="inline-flex flex-1 items-center justify-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3.5 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50 lg:flex-none"
              >
                <Search className="h-4 w-4" />
                Search
              </button>
              {activeQuery ? (
                <button
                  type="button"
                  onClick={handleClearSearch}
                  className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-3 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336]"
                >
                  <X className="h-4 w-4" />
                  Clear
                </button>
              ) : null}

              <div
                role="group"
                aria-label="View mode"
                className="flex items-center gap-0.5 rounded-lg border border-[#232B40] bg-[#0B0D14] p-0.5"
              >
                <button
                  type="button"
                  aria-label="Grid view"
                  aria-pressed={viewMode === 'grid'}
                  onClick={() => setViewMode('grid')}
                  className={`rounded-md p-1.5 transition ${
                    viewMode === 'grid'
                      ? 'bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)]'
                      : 'text-slate-400 hover:text-slate-200'
                  }`}
                >
                  <LayoutGrid className="h-4 w-4" />
                </button>
                <button
                  type="button"
                  aria-label="Table view"
                  aria-pressed={viewMode === 'table'}
                  onClick={() => setViewMode('table')}
                  className={`rounded-md p-1.5 transition ${
                    viewMode === 'table'
                      ? 'bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)]'
                      : 'text-slate-400 hover:text-slate-200'
                  }`}
                >
                  <List className="h-4 w-4" />
                </button>
              </div>
            </div>
          </form>

          {!isMetadataOnly ? (
            <div className="flex items-center justify-end">
              <label className="inline-flex cursor-pointer items-center gap-2 rounded-lg border border-[#1F2638] bg-[#111520] px-3 py-1.5 text-xs font-medium text-slate-300 transition hover:border-[var(--arr-accent-border)]">
                <input
                  type="checkbox"
                  checked={needsTranslation}
                  onChange={(event) => setNeedsTranslation(event.target.checked)}
                  className="h-3.5 w-3.5 rounded border-[#263049] bg-[#0B0D14] accent-[var(--arr-accent-500)]"
                />
                Needs translation (KeigoSub)
              </label>
            </div>
          ) : null}

          {itemsQuery.isPending ? (
            <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
              Loading catalog…
            </div>
          ) : (
            <>
              {items.length === 0 ? (
                <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
                  No catalog items found.
                </div>
              ) : viewMode === 'grid' ? (
                <div className={`grid ${gridColumnsClass}`}>
                  {items.map((item) => {
                    const key = itemMediaKey(item);
                    const coverUrl = resolveCoverUrl(item.coverRef);
                    const adult = isAdultContentRating(item.contentRating);
                    const inLibrary = isInLibrary(item);
                    const queued = isQueued(item);
                    const busy = isBusy(key);
                    const secondary = item.subtitle ?? item.creators?.join(', ');

                    return (
                      <article
                        key={key}
                        className="group flex flex-col overflow-hidden rounded-xl border border-[#1F2638] bg-[#111520] transition hover:border-[var(--arr-accent-border)]"
                      >
                        <button
                          type="button"
                          onClick={() => handleOpenItem(item)}
                          className="flex flex-1 flex-col text-left"
                        >
                          {coverUrl ? (
                            <div className={`${coverAspectClass} w-full overflow-hidden bg-[#0B0D14]`}>
                              <img
                                src={coverUrl}
                                alt={item.title}
                                loading="lazy"
                                className="h-full w-full object-cover transition duration-200 group-hover:scale-[1.02]"
                              />
                            </div>
                          ) : (
                            <div
                              className={`flex ${coverAspectClass} w-full items-center justify-center bg-[#0B0D14] text-xs uppercase tracking-wider text-slate-500`}
                            >
                              No cover
                            </div>
                          )}

                          <div className="flex flex-1 flex-col gap-1.5 p-3">
                            <div className="flex flex-wrap items-center gap-1">
                              {inLibrary ? <Badge tone="emerald">In Library</Badge> : null}
                              {!inLibrary && queued ? <Badge tone="amber">Queued</Badge> : null}
                              {adult ? <Badge tone="rose">{item.contentRating}</Badge> : null}
                              {item.language ? <Badge>{item.language}</Badge> : null}
                            </div>
                            <h3 className="line-clamp-2 text-sm font-semibold text-white">
                              {item.title}
                            </h3>
                            {secondary ? (
                              <p className="line-clamp-1 text-xs text-slate-400">{secondary}</p>
                            ) : null}
                          </div>
                        </button>

                        {!isMetadataOnly ? (
                          <div className="border-t border-[#1A2030] px-3 py-2">
                            <button
                              type="button"
                              disabled={busy || inLibrary || queued}
                              onClick={() => void handleQuickQueue(item)}
                              aria-label={`Queue ${item.title}`}
                              className="inline-flex w-full items-center justify-center gap-1 rounded-md border border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] px-2.5 py-1.5 text-xs font-medium text-[var(--arr-accent-text)] transition hover:brightness-110 disabled:cursor-not-allowed disabled:border-[#232B40] disabled:bg-transparent disabled:text-slate-500"
                            >
                              {inLibrary ? (
                                'In Library'
                              ) : queued ? (
                                'Queued'
                              ) : (
                                <>
                                  <Plus className="h-3.5 w-3.5" />
                                  {busy ? 'Queueing…' : 'Queue'}
                                </>
                              )}
                            </button>
                          </div>
                        ) : null}
                      </article>
                    );
                  })}
                </div>
              ) : (
                <div className="overflow-x-auto rounded-xl border border-[#1F2638] bg-[#111520]">
                  <table className="w-full text-left text-sm">
                    <thead className="border-b border-[#1F2638] text-[11px] uppercase tracking-wide text-slate-500">
                      <tr>
                        <th className="px-4 py-2.5 font-medium">Title</th>
                        <th className="px-4 py-2.5 font-medium">Creator</th>
                        <th className="px-4 py-2.5 font-medium">Lang</th>
                        <th className="px-4 py-2.5 font-medium">Rating</th>
                        <th className="px-4 py-2.5 font-medium">Status</th>
                        <th className="px-4 py-2.5 text-right font-medium">Action</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-[#1A2030]">
                      {items.map((item) => {
                        const key = itemMediaKey(item);
                        const adult = isAdultContentRating(item.contentRating);
                        const inLibrary = isInLibrary(item);
                        const queued = isQueued(item);
                        const busy = isBusy(key);
                        const coverUrl = resolveCoverUrl(item.coverRef);
                        const secondary = item.subtitle ?? item.creators?.join(', ') ?? '—';

                        return (
                          <tr key={key} className="hover:bg-[#151B2A]">
                            <td className="px-4 py-2.5">
                              <button
                                type="button"
                                onClick={() => handleOpenItem(item)}
                                className="flex items-center gap-3 text-left font-medium text-white hover:text-[var(--arr-accent-text)]"
                              >
                                {coverUrl ? (
                                  <img
                                    src={coverUrl}
                                    alt={item.title}
                                    loading="lazy"
                                    className="h-10 w-8 shrink-0 rounded object-cover"
                                  />
                                ) : null}
                                <span className="line-clamp-1">{item.title}</span>
                              </button>
                            </td>
                            <td className="px-4 py-2.5 text-xs text-slate-400">{secondary}</td>
                            <td className="px-4 py-2.5 text-xs text-slate-400">
                              {item.language ?? '—'}
                            </td>
                            <td className="px-4 py-2.5">
                              <Badge tone={adult ? 'rose' : 'sky'}>{item.contentRating}</Badge>
                            </td>
                            <td className="px-4 py-2.5">
                              {inLibrary ? (
                                <Badge tone="emerald">In Library</Badge>
                              ) : queued ? (
                                <Badge tone="amber">Queued</Badge>
                              ) : (
                                <span className="text-xs text-slate-500">—</span>
                              )}
                            </td>
                            <td className="px-4 py-2.5 text-right">
                              {!isMetadataOnly ? (
                                <button
                                  type="button"
                                  disabled={busy || inLibrary || queued}
                                  onClick={() => void handleQuickQueue(item)}
                                  aria-label={`Queue ${item.title}`}
                                  className="inline-flex items-center gap-1 rounded-md border border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] px-2.5 py-1 text-xs font-medium text-[var(--arr-accent-text)] transition hover:brightness-110 disabled:cursor-not-allowed disabled:opacity-45"
                                >
                                  <Plus className="h-3.5 w-3.5" />
                                  Queue
                                </button>
                              ) : null}
                            </td>
                          </tr>
                        );
                      })}
                    </tbody>
                  </table>
                </div>
              )}

              {items.length > 0 || page > 1 ? (
                <div className="flex items-center justify-between border-t border-[#1F2638] pt-4">
                  <button
                    type="button"
                    disabled={page <= 1 || loadingItems}
                    onClick={() => setPage((current) => Math.max(1, current - 1))}
                    className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-40"
                  >
                    <ChevronLeft className="h-4 w-4" />
                    Previous
                  </button>
                  <span className="text-xs text-slate-400 tabular-nums">Page {page}</span>
                  <button
                    type="button"
                    disabled={nextDisabled}
                    onClick={() => setPage((current) => current + 1)}
                    className="inline-flex items-center gap-1 rounded-lg border border-[#263049] bg-[#141926] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1C2336] disabled:opacity-40"
                  >
                    Next
                    <ChevronRight className="h-4 w-4" />
                  </button>
                </div>
              ) : null}
            </>
          )}
        </>
      )}

      {openModal ? (
        <BrowseDetailModal
          selectedItem={openModal.item}
          detail={detail}
          coverUrl={detailCoverUrl}
          loadingDetail={detailQuery.isPending}
          detailError={activeModalError}
          requesting={modalRequesting}
          isMetadataOnly={isMetadataOnly}
          inLibrary={isInLibrary(openModal.item)}
          queued={isQueued(openModal.item)}
          onClose={handleCloseModal}
          onDownload={(target) => void handleDownload(target)}
        />
      ) : null}
    </div>
  );
}
