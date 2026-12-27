import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import {
  ChevronLeft,
  ChevronRight,
  Compass,
  Download,
  Puzzle,
  RefreshCw,
  Search,
  X,
} from 'lucide-react';
import { isAbortError, useLatestRequest } from './async';
import { ApiError, isSafeHttpOrRelativeUrl, requestJson } from './http';
import { Badge, ErrorBanner, Modal, NoticeBanner } from './ui';

export interface ArrCatalogProvider {
  id: string;
  name: string;
  enabled: boolean;
  ecosystem?: string | null;
}

export interface ArrCatalogItem {
  providerId: string;
  externalId: string;
  canonicalUrl?: string | null;
  title: string;
  subtitle?: string | null;
  creators?: string[];
  tags?: string[];
  language?: string | null;
  contentRating: string;
  coverRef?: string | null;
}

export interface ArrCatalogDetail extends ArrCatalogItem {
  description?: string | null;
  previewRefs?: string[];
  unitCount?: number | null;
  releaseDate?: string | null;
}

function resolveCoverUrl(coverRef?: string | null): string | null {
  if (!coverRef || !coverRef.trim()) return null;
  const trimmed = coverRef.trim();
  if (trimmed.startsWith('/') || trimmed.includes('://')) {
    return isSafeHttpOrRelativeUrl(trimmed) ? trimmed : null;
  }
  return `/api/v1/catalog/cover/${encodeURIComponent(trimmed)}`;
}

function isAdultContentRating(rating: string): boolean {
  const lower = rating.trim().toLowerCase();
  return (
    lower === 'adult' ||
    lower === 'nsfw' ||
    lower === 'r18' ||
    lower === 'explicit' ||
    lower === 'mature'
  );
}

export function ArrBrowseView({
  appName,
  username,
  onOpenExtensions,
}: {
  appName: string;
  username?: string | null;
  onOpenExtensions: () => void;
}) {
  const [providers, setProviders] = useState<ArrCatalogProvider[]>([]);
  const [selectedProviderId, setSelectedProviderId] = useState<string>('');
  const [loadingProviders, setLoadingProviders] = useState(true);

  const [searchInput, setSearchInput] = useState('');
  const [activeQuery, setActiveQuery] = useState('');
  const [page, setPage] = useState(1);

  const [items, setItems] = useState<ArrCatalogItem[]>([]);
  const [hasMore, setHasMore] = useState<boolean | undefined>(undefined);
  const [loadingItems, setLoadingItems] = useState(false);

  const [selectedItem, setSelectedItem] = useState<ArrCatalogItem | null>(null);
  const [detail, setDetail] = useState<ArrCatalogDetail | null>(null);
  const [loadingDetail, setLoadingDetail] = useState(false);
  const [detailError, setDetailError] = useState<string | null>(null);
  const [requesting, setRequesting] = useState(false);

  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const providersRequest = useLatestRequest();
  const itemsRequest = useLatestRequest();
  const detailRequest = useLatestRequest();
  const activeModalRef = useRef<{ generation: number; itemKey: string | null }>({
    generation: 0,
    itemKey: null,
  });

  const selectedProvider = providers.find((provider) => provider.id === selectedProviderId) ?? null;

  const loadProviders = useCallback(async () => {
    const handle = providersRequest.begin();
    setLoadingProviders(true);
    setError(null);
    try {
      const status = await requestJson<{ providers?: ArrCatalogProvider[] }>(
        '/api/v1/system/status',
        { signal: handle.signal },
      );
      if (!handle.isCurrent()) return;
      const enabled = (status.providers ?? []).filter((provider) => provider.enabled);
      setProviders(enabled);
      setSelectedProviderId((current) =>
        current && enabled.some((provider) => provider.id === current)
          ? current
          : (enabled[0]?.id ?? ''),
      );
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(
        caught instanceof ApiError ? caught.message : `Failed to load ${appName} extensions.`,
      );
    } finally {
      if (handle.isCurrent()) {
        setLoadingProviders(false);
      }
    }
  }, [appName, providersRequest]);

  useEffect(() => {
    void loadProviders();
  }, [loadProviders]);

  const loadItems = useCallback(async () => {
    if (!selectedProviderId) {
      itemsRequest.cancel();
      setItems([]);
      setHasMore(undefined);
      setLoadingItems(false);
      return;
    }
    const handle = itemsRequest.begin();
    setLoadingItems(true);
    setError(null);
    try {
      const params = new URLSearchParams({
        providerId: selectedProviderId,
        page: String(page),
      });
      const endpoint = activeQuery.trim()
        ? `/api/v1/catalog/search?${params.toString()}&query=${encodeURIComponent(activeQuery.trim())}`
        : `/api/v1/catalog/browse?${params.toString()}`;
      const payload = await requestJson<{ items?: ArrCatalogItem[]; hasMore?: boolean }>(endpoint, {
        signal: handle.signal,
      });
      if (!handle.isCurrent()) return;
      setItems(payload.items ?? []);
      setHasMore(typeof payload.hasMore === 'boolean' ? payload.hasMore : undefined);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(caught instanceof ApiError ? caught.message : 'Failed to load catalog items.');
      setItems([]);
      setHasMore(undefined);
    } finally {
      if (handle.isCurrent()) {
        setLoadingItems(false);
      }
    }
  }, [activeQuery, itemsRequest, page, selectedProviderId]);

  useEffect(() => {
    if (loadingProviders) return;
    if (selectedProviderId) {
      void loadItems();
    } else {
      itemsRequest.cancel();
      setItems([]);
      setHasMore(undefined);
      setLoadingItems(false);
    }
  }, [itemsRequest, loadItems, loadingProviders, selectedProviderId]);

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

  function handleCloseModal() {
    activeModalRef.current = {
      generation: activeModalRef.current.generation + 1,
      itemKey: null,
    };
    detailRequest.cancel();
    setLoadingDetail(false);
    setDetailError(null);
    setRequesting(false);
    setSelectedItem(null);
    setDetail(null);
  }

  async function handleOpenItem(item: ArrCatalogItem) {
    activeModalRef.current = {
      generation: activeModalRef.current.generation + 1,
      itemKey: `${item.providerId}:${item.externalId}`,
    };
    const handle = detailRequest.begin();
    setSelectedItem(item);
    setDetail(null);
    setDetailError(null);
    setRequesting(false);
    setLoadingDetail(true);
    try {
      const loaded = await requestJson<ArrCatalogDetail>(
        `/api/v1/catalog/${encodeURIComponent(item.providerId)}/${encodeURIComponent(item.externalId)}`,
        { signal: handle.signal },
      );
      if (!handle.isCurrent()) return;
      setDetail(loaded);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setDetailError(caught instanceof ApiError ? caught.message : 'Failed to load item details.');
    } finally {
      if (handle.isCurrent()) {
        setLoadingDetail(false);
      }
    }
  }

  async function handleDownload(target: ArrCatalogDetail) {
    const targetItemKey = `${target.providerId}:${target.externalId}`;
    const requestGeneration = activeModalRef.current.generation;
    const isSameModalOpen = () =>
      activeModalRef.current.generation === requestGeneration &&
      activeModalRef.current.itemKey === targetItemKey;

    setRequesting(true);
    setDetailError(null);
    setNotice(null);
    try {
      await requestJson('/api/v1/requests', {
        method: 'POST',
        body: JSON.stringify({
          providerId: target.providerId,
          externalId: target.externalId,
          title: target.title,
          requestedBy: username ?? 'admin',
          creators: target.creators ?? [],
          tags: target.tags ?? [],
          options: {
            isAdult: isAdultContentRating(target.contentRating),
          },
        }),
      });
      setNotice(`Queued "${target.title}" for download.`);
      if (!isSameModalOpen()) return;
      activeModalRef.current = {
        generation: activeModalRef.current.generation + 1,
        itemKey: null,
      };
      detailRequest.cancel();
      setRequesting(false);
      setSelectedItem(null);
      setDetail(null);
      setDetailError(null);
    } catch (caught) {
      if (!isSameModalOpen()) return;
      setDetailError(
        caught instanceof ApiError ? caught.message : 'Failed to queue download request.',
      );
    } finally {
      if (isSameModalOpen()) {
        setRequesting(false);
      }
    }
  }

  const isMetadataOnly = selectedProvider?.ecosystem === 'metadata';
  const nextDisabled =
    loadingItems || (hasMore === undefined ? items.length === 0 : !hasMore);

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Browse</h1>
          <p className="mt-1 text-sm text-slate-400">
            Explore enabled {appName} extensions and queue items directly to your library.
          </p>
        </div>
        <button
          type="button"
          onClick={() => void (providers.length > 0 ? loadItems() : loadProviders())}
          disabled={loadingProviders || loadingItems}
          className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
        >
          <RefreshCw
            className={`h-4 w-4 ${loadingProviders || loadingItems ? 'animate-spin' : ''}`}
          />
          Refresh
        </button>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      {loadingProviders ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading enabled extensions…
        </div>
      ) : providers.length === 0 ? (
        <div className="flex flex-col items-center justify-center rounded-xl border border-[#1F2638] bg-[#111520] px-6 py-14 text-center">
          <div className="flex h-12 w-12 items-center justify-center rounded-full bg-indigo-500/15 text-indigo-300 ring-1 ring-indigo-500/30">
            <Compass className="h-6 w-6" />
          </div>
          <h2 className="mt-4 text-base font-semibold text-white">No enabled extensions</h2>
          <p className="mt-1 max-w-md text-sm text-slate-400">
            Add a repository and approve an extension to browse catalogs directly in {appName}.
          </p>
          <button
            type="button"
            onClick={onOpenExtensions}
            className="mt-5 inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500"
          >
            <Puzzle className="h-4 w-4" />
            Open Extensions
          </button>
        </div>
      ) : (
        <>
          <form
            onSubmit={handleSearchSubmit}
            className="grid grid-cols-1 gap-3 rounded-xl border border-[#1F2638] bg-[#111520] p-4 sm:grid-cols-[220px_1fr_auto]"
          >
            <select
              aria-label="Provider"
              value={selectedProviderId}
              onChange={(event) => {
                setSelectedProviderId(event.target.value);
                setPage(1);
                handleCloseModal();
              }}
              className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-indigo-500 focus:outline-none"
            >
              {providers.map((provider) => (
                <option key={provider.id} value={provider.id}>
                  {provider.name}
                </option>
              ))}
            </select>

            <div className="relative">
              <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-slate-500" />
              <input
                type="search"
                aria-label="Search catalog"
                value={searchInput}
                onChange={(event) => setSearchInput(event.target.value)}
                placeholder="Search titles, creators, or work codes…"
                className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pl-9 pr-3 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
              />
            </div>

            <div className="flex gap-2">
              <button
                type="submit"
                disabled={loadingItems}
                className="inline-flex flex-1 items-center justify-center gap-1.5 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50 sm:flex-none"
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
            </div>
          </form>

          {loadingItems ? (
            <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
              Loading catalog…
            </div>
          ) : (
            <>
              {items.length === 0 ? (
                <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
                  No catalog items found. Try entering a search query or check your extension settings.
                </div>
              ) : (
                <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
                  {items.map((item) => {
                    const coverUrl = resolveCoverUrl(item.coverRef);
                    const adult = isAdultContentRating(item.contentRating);
                    return (
                      <button
                        key={`${item.providerId}:${item.externalId}`}
                        type="button"
                        onClick={() => void handleOpenItem(item)}
                        className="flex flex-col overflow-hidden rounded-xl border border-[#1F2638] bg-[#111520] text-left transition hover:border-indigo-500/45 hover:bg-[#151B2A]"
                      >
                        {coverUrl ? (
                          <div className="aspect-[4/3] w-full overflow-hidden bg-[#0B0D14]">
                            <img
                              src={coverUrl}
                              alt={item.title}
                              loading="lazy"
                              className="h-full w-full object-cover"
                            />
                          </div>
                        ) : (
                          <div className="flex aspect-[4/3] w-full items-center justify-center bg-[#0B0D14] text-xs uppercase tracking-wider text-slate-500">
                            No cover
                          </div>
                        )}
                        <div className="flex flex-1 flex-col gap-2 p-4">
                          <div className="flex flex-wrap items-center gap-1.5">
                            <Badge tone={adult ? 'amber' : 'sky'}>{item.contentRating}</Badge>
                            {item.language ? <Badge>{item.language}</Badge> : null}
                          </div>
                          <h3 className="line-clamp-2 text-sm font-semibold text-white">
                            {item.title}
                          </h3>
                          {item.subtitle || (item.creators && item.creators.length > 0) ? (
                            <p className="line-clamp-1 text-xs text-slate-400">
                              {item.subtitle ?? item.creators?.join(', ')}
                            </p>
                          ) : null}
                          <span className="mt-auto font-mono text-[11px] text-slate-500">
                            {item.externalId}
                          </span>
                        </div>
                      </button>
                    );
                  })}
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
                  <span className="text-xs text-slate-400">Page {page}</span>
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

      {selectedItem ? (
        <Modal
          title={detail?.title ?? selectedItem.title}
          subtitle={
            detail?.subtitle ??
            selectedItem.subtitle ??
            (selectedItem.creators?.length ? selectedItem.creators.join(', ') : selectedItem.externalId)
          }
          onClose={handleCloseModal}
          maxWidthClass="max-w-2xl"
        >
          {loadingDetail ? (
            <div className="py-10 text-center text-sm text-slate-400">Loading details…</div>
          ) : detail ? (
            <div className="space-y-4">
              {detailError ? <ErrorBanner message={detailError} /> : null}

              {resolveCoverUrl(detail.coverRef) ? (
                <div className="overflow-hidden rounded-lg border border-[#1F2638] bg-[#0B0D14]">
                  <img
                    src={resolveCoverUrl(detail.coverRef) ?? ''}
                    alt={detail.title}
                    className="max-h-72 w-full object-contain"
                  />
                </div>
              ) : null}

              <div className="flex flex-wrap items-center gap-2 text-xs">
                <Badge tone={isAdultContentRating(detail.contentRating) ? 'amber' : 'sky'}>
                  {detail.contentRating}
                </Badge>
                <Badge tone="indigo">{detail.providerId}</Badge>
                {detail.language ? <Badge>{detail.language}</Badge> : null}
                {detail.releaseDate ? <Badge>{detail.releaseDate}</Badge> : null}
                {typeof detail.unitCount === 'number' ? (
                  <Badge>{detail.unitCount} units</Badge>
                ) : null}
              </div>

              {detail.creators && detail.creators.length > 0 ? (
                <div className="text-xs text-slate-300">
                  <span className="font-semibold text-slate-400">Creators: </span>
                  {detail.creators.join(', ')}
                </div>
              ) : null}

              {detail.description ? (
                <p className="whitespace-pre-line text-sm text-slate-300">{detail.description}</p>
              ) : null}

              {detail.tags && detail.tags.length > 0 ? (
                <div className="flex flex-wrap gap-1.5">
                  {detail.tags.map((tag) => (
                    <Badge key={tag}>{tag}</Badge>
                  ))}
                </div>
              ) : null}

              {isMetadataOnly ? (
                <p className="rounded-lg border border-[#1F2638] bg-[#0B0D14] px-3 py-2 text-xs text-slate-400">
                  Metadata-only provider — download unavailable.
                </p>
              ) : null}

              <div className="flex justify-end gap-2 border-t border-[#1F2638] pt-4">
                <button
                  type="button"
                  onClick={handleCloseModal}
                  className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336]"
                >
                  Close
                </button>
                <button
                  type="button"
                  disabled={requesting || isMetadataOnly}
                  onClick={() => void handleDownload(detail)}
                  className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
                >
                  <Download className="h-4 w-4" />
                  {requesting ? 'Queueing…' : 'Download'}
                </button>
              </div>
            </div>
          ) : (
            <div className="space-y-4">
              {detailError ? (
                <ErrorBanner message={detailError} />
              ) : (
                <p className="py-6 text-center text-sm text-slate-400">Unable to load details.</p>
              )}
              <div className="flex justify-end border-t border-[#1F2638] pt-4">
                <button
                  type="button"
                  onClick={handleCloseModal}
                  className="rounded-lg border border-[#263049] bg-[#141926] px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#1C2336]"
                >
                  Close
                </button>
              </div>
            </div>
          )}
        </Modal>
      ) : null}
    </div>
  );
}
