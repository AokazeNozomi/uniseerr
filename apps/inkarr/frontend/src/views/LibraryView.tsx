import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ArrowDown,
  ArrowUp,
  ArrowUpDown,
  BookOpen,
  FileCode2,
  FolderSync,
  LayoutGrid,
  List,
  RefreshCw,
  Search,
  X,
} from 'lucide-react';
import {
  Badge,
  ErrorBanner,
  isAbortError,
  useBusyIds,
  useDebouncedValue,
  useLatestRequest,
  useToast,
} from '@uniseerr/arr-ui';
import { api, ApiError, isSafeHttpOrRelativeUrl } from '../api/client';
import type { HydrationStatus, LibraryWork } from '../api/types';
import { LibraryWorkDrawer, metadataStatusBadge } from './LibraryWorkDrawer';

type LibraryFilter = 'all' | 'matched' | 'missing' | 'unmatched' | 'error' | 'adult';
type LibraryViewMode = 'table' | 'grid';
type LibrarySortColumn = 'title' | 'chapterCount' | 'pageCount' | 'status';

const SEARCH_DEBOUNCE_MS = 150;

const STATUS_SORT_RANK: Record<HydrationStatus, number> = {
  hydrated: 0,
  pending: 1,
  missing: 2,
  unmatched: 3,
  error: 4,
};

const FILTER_OPTIONS: ReadonlyArray<{ id: LibraryFilter; label: string }> = [
  { id: 'all', label: 'All' },
  { id: 'matched', label: 'Matched' },
  { id: 'missing', label: 'No Metadata' },
  { id: 'unmatched', label: 'Unmatched' },
  { id: 'error', label: 'Error' },
  { id: 'adult', label: '18+' },
];

function workCompositeKey(work: LibraryWork): string {
  return `${work.providerId}:${work.id}`;
}

function matchesFilter(work: LibraryWork, filter: LibraryFilter): boolean {
  switch (filter) {
    case 'matched':
      return work.hydrationStatus === 'hydrated';
    case 'missing':
      return work.hydrationStatus === 'missing' || work.hydrationStatus === 'pending';
    case 'unmatched':
      return work.hydrationStatus === 'unmatched';
    case 'error':
      return work.hydrationStatus === 'error';
    case 'adult':
      return work.isAdult;
    case 'all':
    default:
      return true;
  }
}

function sanitizeUiMessage(message: string | null | undefined, fallback: string): string {
  if (!message || /hydrat/i.test(message)) {
    return fallback;
  }
  return message;
}

export interface LibraryViewProps {
  onWorksChange?: (works: readonly LibraryWork[]) => void;
}

export function LibraryView({ onWorksChange }: LibraryViewProps = {}) {
  const toast = useToast();
  const [works, setWorks] = useState<LibraryWork[]>([]);
  const [query, setQuery] = useState('');
  const [activeFilter, setActiveFilter] = useState<LibraryFilter>('all');
  const [viewMode, setViewMode] = useState<LibraryViewMode>('table');
  const [sortColumn, setSortColumn] = useState<LibrarySortColumn>('title');
  const [sortDirection, setSortDirection] = useState<'asc' | 'desc'>('asc');
  const [selectedKeys, setSelectedKeys] = useState<ReadonlySet<string>>(() => new Set());
  const [activeWorkKey, setActiveWorkKey] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [scanning, setScanning] = useState(false);
  const [checkingDue, setCheckingDue] = useState(false);
  const [bulkBusy, setBulkBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [failedCoverUrls, setFailedCoverUrls] = useState<Set<string>>(() => new Set());

  const debouncedQuery = useDebouncedValue(query, SEARCH_DEBOUNCE_MS);
  const { addBusyId, removeBusyId, isBusy } = useBusyIds();
  const loadRequest = useLatestRequest();
  const selectAllRef = useRef<HTMLInputElement | null>(null);
  const onWorksChangeRef = useRef(onWorksChange);

  useEffect(() => {
    onWorksChangeRef.current = onWorksChange;
  }, [onWorksChange]);

  const markCoverFailed = useCallback((url: string) => {
    setFailedCoverUrls((current) => {
      if (current.has(url)) return current;
      const next = new Set(current);
      next.add(url);
      return next;
    });
  }, []);

  const loadLibrary = useCallback(async () => {
    const handle = loadRequest.begin();
    setLoading(true);
    setError(null);
    try {
      const items = await api.getLibrary(handle.signal);
      if (!handle.isCurrent()) return;
      setFailedCoverUrls(new Set());
      setWorks(items);
      const validKeys = new Set(items.map(workCompositeKey));
      setSelectedKeys((current) => {
        if (current.size === 0) return current;
        const next = new Set<string>();
        for (const key of current) {
          if (validKeys.has(key)) next.add(key);
        }
        return next.size === current.size ? current : next;
      });
      setActiveWorkKey((current) => (current && validKeys.has(current) ? current : null));
      onWorksChangeRef.current?.(items);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(caught instanceof ApiError ? caught.message : 'Failed to load library.');
    } finally {
      if (handle.isCurrent()) {
        setLoading(false);
      }
    }
  }, [loadRequest]);

  useEffect(() => {
    void loadLibrary();
  }, [loadLibrary]);

  const filterCounts = useMemo<Record<LibraryFilter, number>>(() => {
    const counts: Record<LibraryFilter, number> = {
      all: works.length,
      matched: 0,
      missing: 0,
      unmatched: 0,
      error: 0,
      adult: 0,
    };
    for (const work of works) {
      if (work.hydrationStatus === 'hydrated') counts.matched += 1;
      if (work.hydrationStatus === 'missing' || work.hydrationStatus === 'pending') {
        counts.missing += 1;
      }
      if (work.hydrationStatus === 'unmatched') counts.unmatched += 1;
      if (work.hydrationStatus === 'error') counts.error += 1;
      if (work.isAdult) counts.adult += 1;
    }
    return counts;
  }, [works]);

  const normalizedQuery = debouncedQuery.trim().toLowerCase();

  const visibleWorks = useMemo(() => {
    const filtered = works.filter((work) => {
      if (!matchesFilter(work, activeFilter)) return false;
      if (!normalizedQuery) return true;
      const canonicalValues = Object.entries(work.canonicalIds)
        .map(([key, value]) => `${key}:${value}`.toLowerCase())
        .join(' ');
      const tagsText = work.tags.join(' ').toLowerCase();
      return (
        work.title.toLowerCase().includes(normalizedQuery) ||
        (work.author ?? '').toLowerCase().includes(normalizedQuery) ||
        canonicalValues.includes(normalizedQuery) ||
        tagsText.includes(normalizedQuery)
      );
    });
    const multiplier = sortDirection === 'asc' ? 1 : -1;
    return [...filtered].sort((left, right) => {
      switch (sortColumn) {
        case 'chapterCount':
          return (left.chapterCount - right.chapterCount) * multiplier;
        case 'pageCount':
          return (left.pageCount - right.pageCount) * multiplier;
        case 'status':
          return (
            (STATUS_SORT_RANK[left.hydrationStatus] - STATUS_SORT_RANK[right.hydrationStatus]) *
            multiplier
          );
        case 'title':
        default:
          return left.title.localeCompare(right.title) * multiplier;
      }
    });
  }, [activeFilter, normalizedQuery, sortColumn, sortDirection, works]);

  const visibleKeys = useMemo(() => visibleWorks.map(workCompositeKey), [visibleWorks]);
  const selectedVisibleCount = useMemo(
    () => visibleKeys.filter((key) => selectedKeys.has(key)).length,
    [selectedKeys, visibleKeys],
  );
  const allVisibleSelected = visibleKeys.length > 0 && selectedVisibleCount === visibleKeys.length;
  const someVisibleSelected = selectedVisibleCount > 0 && !allVisibleSelected;

  useEffect(() => {
    if (selectAllRef.current) {
      selectAllRef.current.indeterminate = someVisibleSelected;
    }
  }, [someVisibleSelected]);

  const activeWork = useMemo(
    () =>
      activeWorkKey
        ? (works.find((work) => workCompositeKey(work) === activeWorkKey) ?? null)
        : null,
    [activeWorkKey, works],
  );

  function toggleSort(column: LibrarySortColumn) {
    if (sortColumn === column) {
      setSortDirection((current) => (current === 'asc' ? 'desc' : 'asc'));
    } else {
      setSortColumn(column);
      setSortDirection(column === 'chapterCount' || column === 'pageCount' ? 'desc' : 'asc');
    }
  }

  function toggleWorkSelected(key: string) {
    setSelectedKeys((current) => {
      const next = new Set(current);
      if (next.has(key)) {
        next.delete(key);
      } else {
        next.add(key);
      }
      return next;
    });
  }

  function toggleAllVisible() {
    setSelectedKeys((current) => {
      const next = new Set(current);
      if (allVisibleSelected) {
        for (const key of visibleKeys) next.delete(key);
      } else {
        for (const key of visibleKeys) next.add(key);
      }
      return next;
    });
  }

  async function handleCheckDueUpdates() {
    setCheckingDue(true);
    try {
      const summary = await api.checkDueUpdates();
      const parts = [
        `Checked ${summary.checked} work${summary.checked === 1 ? '' : 's'}`,
        summary.enqueued > 0
          ? `${summary.enqueued} update${summary.enqueued === 1 ? '' : 's'} queued`
          : 'no new chapters',
      ];
      if (summary.skipped > 0) {
        parts.push(`${summary.skipped} skipped`);
      }
      if (summary.rateLimitedExtensions.length > 0) {
        parts.push(`rate-limited: ${summary.rateLimitedExtensions.join(', ')}`);
      }
      toast.success(`${parts.join(', ')}.`);
      if (summary.checked > 0 || summary.enqueued > 0) {
        await loadLibrary();
      }
    } catch (caught) {
      toast.error(caught instanceof ApiError ? caught.message : 'Failed to check due updates.');
    } finally {
      setCheckingDue(false);
    }
  }

  async function handleToggleMonitoring(work: LibraryWork, monitored: boolean) {
    const key = workCompositeKey(work);
    addBusyId(key);
    try {
      const updated = await api.setWorkMonitoring(work.id, monitored, work.providerId);
      setWorks((current) => {
        const next = current.map((item) =>
          workCompositeKey(item) === key ? updated : item,
        );
        onWorksChangeRef.current?.(next);
        return next;
      });
      toast.success(
        monitored
          ? `Monitoring enabled for "${work.title}".`
          : `Monitoring disabled for "${work.title}".`,
      );
    } catch (caught) {
      toast.error(caught instanceof ApiError ? caught.message : 'Failed to update monitoring.');
    } finally {
      removeBusyId(key);
    }
  }

  async function handleCheckWorkUpdates(work: LibraryWork) {
    const key = workCompositeKey(work);
    addBusyId(key);
    try {
      const result = await api.checkWorkUpdates(work.id, work.providerId);
      if (result.rateLimited) {
        toast.warning(`"${work.title}" check deferred due to extension rate limit.`);
      } else if (result.reason === 'active_request') {
        toast.warning(`"${work.title}" already has an active download request.`);
      } else if (result.reason === 'extension_unavailable') {
        toast.warning(`Source extension for "${work.title}" is not available.`);
      } else if (result.reason === 'series_finished') {
        toast.success(`"${work.title}" is marked ${result.seriesStatus ?? 'finished'}; monitoring stopped.`);
      } else if (result.enqueued > 0) {
        toast.success(
          `Queued ${result.newChapters} new chapter${result.newChapters === 1 ? '' : 's'} for "${work.title}".`,
        );
      } else {
        toast.success(`No new chapters found for "${work.title}".`);
      }
      await loadLibrary();
    } catch (caught) {
      toast.error(caught instanceof ApiError ? caught.message : 'Failed to check updates.');
    } finally {
      removeBusyId(key);
    }
  }

  async function handleRescanLibrary() {
    setScanning(true);
    setError(null);
    try {
      const result = await api.scanLibrary();
      const fallbackMessage =
        typeof result.scannedWorks === 'number'
          ? `Library scan completed (${result.scannedWorks} works).`
          : 'Library scan completed.';
      toast.success(sanitizeUiMessage(result.message, fallbackMessage));
      await loadLibrary();
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to rescan library.';
      setError(message);
      toast.error(message);
    } finally {
      setScanning(false);
    }
  }

  async function handleRefreshMetadata(work: LibraryWork) {
    const key = workCompositeKey(work);
    addBusyId(key);
    try {
      const result = await api.hydrateLibraryWork(work.id, work.providerId);
      toast.success(sanitizeUiMessage(result.message, `Refreshed metadata for "${work.title}".`));
      await loadLibrary();
    } catch (caught) {
      toast.error(caught instanceof ApiError ? caught.message : 'Failed to refresh metadata.');
    } finally {
      removeBusyId(key);
    }
  }

  async function handleReinjectComicInfo(work: LibraryWork) {
    const key = workCompositeKey(work);
    addBusyId(key);
    try {
      const result = await api.reinjectComicInfo(work.id, work.providerId);
      toast.success(
        sanitizeUiMessage(result.message, `Re-injected ComicInfo.xml for "${work.title}".`),
      );
      await loadLibrary();
    } catch (caught) {
      toast.error(
        caught instanceof ApiError ? caught.message : 'Failed to re-inject ComicInfo.xml.',
      );
    } finally {
      removeBusyId(key);
    }
  }

  async function runBulkAction(action: 'metadata' | 'comicinfo') {
    const targets = works.filter((work) => selectedKeys.has(workCompositeKey(work)));
    if (targets.length === 0 || bulkBusy) return;

    setBulkBusy(true);
    const targetKeys = targets.map(workCompositeKey);
    for (const key of targetKeys) addBusyId(key);

    try {
      const settled = await Promise.allSettled(
        targets.map((work) =>
          action === 'metadata'
            ? api.hydrateLibraryWork(work.id, work.providerId)
            : api.reinjectComicInfo(work.id, work.providerId),
        ),
      );

      let succeeded = 0;
      const failedKeys = new Set<string>();
      settled.forEach((outcome, index) => {
        if (outcome.status === 'fulfilled') {
          succeeded += 1;
        } else {
          failedKeys.add(targetKeys[index]);
        }
      });

      const failed = failedKeys.size;
      const verbPast =
        action === 'metadata' ? 'Refreshed metadata' : 'Re-injected ComicInfo.xml';
      const verbInf =
        action === 'metadata' ? 'refresh metadata' : 're-inject ComicInfo.xml';

      if (failed === 0) {
        toast.success(`${verbPast} for ${succeeded} of ${targets.length} works.`);
      } else if (succeeded > 0) {
        toast.warning(
          `${verbPast} for ${succeeded} of ${targets.length} works (${failed} failed).`,
        );
      } else {
        toast.error(`Failed to ${verbInf} for ${failed} work${failed === 1 ? '' : 's'}.`);
      }

      setSelectedKeys(failedKeys);
      await loadLibrary();
    } finally {
      for (const key of targetKeys) removeBusyId(key);
      setBulkBusy(false);
    }
  }

  function renderSortIcon(column: LibrarySortColumn) {
    if (sortColumn !== column) return <ArrowUpDown className="h-3.5 w-3.5 text-slate-600" />;
    return sortDirection === 'asc' ? (
      <ArrowUp className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    ) : (
      <ArrowDown className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    );
  }

  return (
    <div className="space-y-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Library</h1>
        <div className="flex flex-wrap items-center gap-2">
          <div className="relative flex-1 sm:flex-none">
            <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
            <input
              type="search"
              aria-label="Filter library"
              value={query}
              onChange={(event) => setQuery(event.target.value)}
              placeholder="Filter works…"
              className="w-full rounded-lg border border-[#232B40] bg-[#111520] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none sm:w-56"
            />
          </div>

          <div
            role="group"
            aria-label="View mode"
            className="flex items-center gap-0.5 rounded-lg border border-[#232B40] bg-[#0B0D14] p-0.5"
          >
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
          </div>

          <button
            type="button"
            onClick={() => void handleCheckDueUpdates()}
            disabled={checkingDue}
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${checkingDue ? 'animate-spin' : ''}`} />
            Check Due Updates
          </button>

          <button
            type="button"
            onClick={() => void handleRescanLibrary()}
            disabled={scanning}
            className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-2 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
          >
            <FolderSync className={`h-3.5 w-3.5 ${scanning ? 'animate-spin' : ''}`} />
            Rescan Library
          </button>

          <button
            type="button"
            onClick={() => void loadLibrary()}
            disabled={loading}
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`} />
            Refresh
          </button>
        </div>
      </div>

      {error ? <ErrorBanner message={error} /> : null}

      <div
        role="group"
        aria-label="Status filters"
        className="flex flex-wrap items-center gap-1.5"
      >
        {FILTER_OPTIONS.map((option) => {
          const active = activeFilter === option.id;
          return (
            <button
              key={option.id}
              type="button"
              aria-pressed={active}
              onClick={() => setActiveFilter(option.id)}
              className={`inline-flex items-center gap-1.5 rounded-full border px-3 py-1 text-xs font-medium transition ${
                active
                  ? 'border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)]'
                  : 'border-[#232B40] bg-[#111520] text-slate-400 hover:border-[#2E3954] hover:text-slate-200'
              }`}
            >
              <span>{option.label}</span>
              <span className="tabular-nums opacity-75">{filterCounts[option.id]}</span>
            </button>
          );
        })}
      </div>

      {selectedKeys.size > 0 ? (
        <div
          role="region"
          aria-label="Bulk actions"
          className="flex flex-wrap items-center justify-between gap-3 rounded-xl border border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] px-4 py-2.5"
        >
          <span className="text-sm font-medium text-white tabular-nums">
            {selectedKeys.size} selected
          </span>
          <div className="flex flex-wrap items-center gap-2">
            <button
              type="button"
              disabled={bulkBusy}
              onClick={() => void runBulkAction('metadata')}
              className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-1.5 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
            >
              <RefreshCw className={`h-3.5 w-3.5 ${bulkBusy ? 'animate-spin' : ''}`} />
              Refresh Metadata
            </button>
            <button
              type="button"
              disabled={bulkBusy}
              onClick={() => void runBulkAction('comicinfo')}
              className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#111520] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
            >
              <FileCode2 className="h-3.5 w-3.5" />
              Re-inject ComicInfo
            </button>
            <button
              type="button"
              disabled={bulkBusy}
              onClick={() => setSelectedKeys(new Set())}
              className="inline-flex items-center gap-1 rounded-lg px-2 py-1.5 text-xs text-slate-300 transition hover:bg-black/25 hover:text-white disabled:opacity-50"
            >
              <X className="h-3.5 w-3.5" />
              Clear
            </button>
          </div>
        </div>
      ) : null}

      {loading && works.length === 0 ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading library…
        </div>
      ) : visibleWorks.length === 0 ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center">
          <BookOpen className="mx-auto mb-3 h-8 w-8 text-slate-600" />
          <p className="text-sm font-medium text-slate-300">No library works found</p>
          <p className="mt-1 text-xs text-slate-500">
            {normalizedQuery || activeFilter !== 'all'
              ? 'Try adjusting your search or filter.'
              : 'Import manga, comics, or doujinshi or rescan your library.'}
          </p>
        </div>
      ) : viewMode === 'table' ? (
        <div className="overflow-x-auto rounded-xl border border-[#1F2638] bg-[#111520]">
          <table className="w-full text-left text-sm">
            <thead className="border-b border-[#1F2638] text-[11px] uppercase tracking-wide text-slate-500">
              <tr>
                <th className="w-10 px-4 py-2.5">
                  <input
                    ref={selectAllRef}
                    type="checkbox"
                    aria-label="Select all visible works"
                    checked={allVisibleSelected}
                    onChange={toggleAllVisible}
                    className="h-4 w-4 rounded border-[#2E3954] bg-[#0B0D14] accent-emerald-500"
                  />
                </th>
                <th
                  className="px-3 py-2.5 font-medium"
                  aria-sort={
                    sortColumn === 'title'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('title')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Title
                    {renderSortIcon('title')}
                  </button>
                </th>
                <th
                  className="px-3 py-2.5 text-right font-medium"
                  aria-sort={
                    sortColumn === 'chapterCount'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('chapterCount')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Chapters
                    {renderSortIcon('chapterCount')}
                  </button>
                </th>
                <th
                  className="px-3 py-2.5 text-right font-medium"
                  aria-sort={
                    sortColumn === 'pageCount'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('pageCount')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Pages
                    {renderSortIcon('pageCount')}
                  </button>
                </th>
                <th
                  className="px-4 py-2.5 font-medium"
                  aria-sort={
                    sortColumn === 'status'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('status')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Status
                    {renderSortIcon('status')}
                  </button>
                </th>
              </tr>
            </thead>
            <tbody className="divide-y divide-[#1A2030]">
              {visibleWorks.map((work) => {
                const workKey = workCompositeKey(work);
                const selected = selectedKeys.has(workKey);
                const statusInfo = metadataStatusBadge(work.hydrationStatus);
                const safeCover = isSafeHttpOrRelativeUrl(work.coverUrl) ? work.coverUrl : null;

                return (
                  <tr
                    key={workKey}
                    onClick={() => setActiveWorkKey(workKey)}
                    className={`cursor-pointer transition ${
                      selected ? 'bg-emerald-500/[0.06]' : 'hover:bg-[#151B2A]'
                    }`}
                  >
                    <td
                      className="px-4 py-2.5"
                      onClick={(event) => event.stopPropagation()}
                    >
                      <input
                        type="checkbox"
                        aria-label={`Select ${work.title}`}
                        checked={selected}
                        onChange={() => toggleWorkSelected(workKey)}
                        className="h-4 w-4 rounded border-[#2E3954] bg-[#0B0D14] accent-emerald-500"
                      />
                    </td>
                    <td className="px-3 py-2.5">
                      <div className="flex items-center gap-3">
                        <div className="flex h-10 w-7 shrink-0 items-center justify-center overflow-hidden rounded border border-[#232B40] bg-[#0B0D14]">
                          {safeCover && !failedCoverUrls.has(safeCover) ? (
                            <img
                              src={safeCover}
                              alt={work.title}
                              loading="lazy"
                              decoding="async"
                              onError={() => markCoverFailed(safeCover)}
                              className="h-full w-full object-cover"
                            />
                          ) : (
                            <BookOpen className="h-3.5 w-3.5 text-emerald-400/60" />
                          )}
                        </div>
                        <div className="min-w-0">
                          <button
                            type="button"
                            onClick={(event) => {
                              event.stopPropagation();
                              setActiveWorkKey(workKey);
                            }}
                            className="block max-w-md truncate text-left font-medium text-white hover:text-[var(--arr-accent-text)]"
                          >
                            {work.title}
                          </button>
                          {work.author ? (
                            <p className="max-w-md truncate text-xs text-slate-400">
                              {work.author}
                            </p>
                          ) : null}
                        </div>
                      </div>
                    </td>
                    <td className="px-3 py-2.5 text-right text-xs text-slate-300 tabular-nums">
                      {work.chapterCount}
                    </td>
                    <td className="px-3 py-2.5 text-right text-xs text-slate-300 tabular-nums">
                      {work.pageCount}
                    </td>
                    <td className="px-4 py-2.5">
                      <div className="flex flex-wrap items-center gap-1.5">
                        <Badge tone={statusInfo.tone}>{statusInfo.label}</Badge>
                        {work.monitored ? <Badge tone="emerald">Monitored</Badge> : null}
                        {work.isAdult ? <Badge tone="rose">18+</Badge> : null}
                      </div>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      ) : (
        <div className="grid grid-cols-2 gap-4 sm:grid-cols-3 lg:grid-cols-4 xl:grid-cols-5 2xl:grid-cols-6">
          {visibleWorks.map((work) => {
            const workKey = workCompositeKey(work);
            const selected = selectedKeys.has(workKey);
            const statusInfo = metadataStatusBadge(work.hydrationStatus);
            const safeCover = isSafeHttpOrRelativeUrl(work.coverUrl) ? work.coverUrl : null;

            return (
              <article
                key={workKey}
                onClick={() => setActiveWorkKey(workKey)}
                className={`group relative flex cursor-pointer flex-col overflow-hidden rounded-xl border bg-[#111520] transition ${
                  selected
                    ? 'border-[var(--arr-accent-border)] ring-1 ring-[var(--arr-accent-ring)]'
                    : 'border-[#1F2638] hover:border-[var(--arr-accent-border)]'
                }`}
              >
                <div
                  className="absolute top-2 left-2 z-10"
                  onClick={(event) => event.stopPropagation()}
                >
                  <input
                    type="checkbox"
                    aria-label={`Select ${work.title}`}
                    checked={selected}
                    onChange={() => toggleWorkSelected(workKey)}
                    className="h-4 w-4 rounded border-[#2E3954] bg-[#0B0D14]/90 accent-emerald-500 shadow"
                  />
                </div>

                <div className="flex aspect-[2/3] w-full items-center justify-center overflow-hidden bg-[#0B0D14]">
                  {safeCover && !failedCoverUrls.has(safeCover) ? (
                    <img
                      src={safeCover}
                      alt={work.title}
                      loading="lazy"
                      decoding="async"
                      onError={() => markCoverFailed(safeCover)}
                      className="h-full w-full object-cover transition duration-200 group-hover:scale-[1.02]"
                    />
                  ) : (
                    <BookOpen className="h-8 w-8 text-emerald-400/50" />
                  )}
                </div>

                <div className="flex flex-1 flex-col gap-1.5 p-3">
                  <div className="flex flex-wrap items-center gap-1">
                    <Badge tone={statusInfo.tone}>{statusInfo.label}</Badge>
                    {work.monitored ? <Badge tone="emerald">Monitored</Badge> : null}
                    {work.isAdult ? <Badge tone="rose">18+</Badge> : null}
                  </div>
                  <h2 className="line-clamp-2 text-sm font-semibold text-white">{work.title}</h2>
                  {work.author ? (
                    <p className="line-clamp-1 text-xs text-slate-400">{work.author}</p>
                  ) : null}
                  <p className="mt-auto pt-1 text-[11px] text-slate-500 tabular-nums">
                    {work.chapterCount} ch · {work.pageCount} pg
                  </p>
                </div>
              </article>
            );
          })}
        </div>
      )}

      {activeWork ? (
        <LibraryWorkDrawer
          work={activeWork}
          busy={isBusy(workCompositeKey(activeWork))}
          coverFailed={Boolean(
            isSafeHttpOrRelativeUrl(activeWork.coverUrl) &&
              activeWork.coverUrl &&
              failedCoverUrls.has(activeWork.coverUrl),
          )}
          onCoverError={markCoverFailed}
          onRefreshMetadata={(work) => void handleRefreshMetadata(work)}
          onReinjectComicInfo={(work) => void handleReinjectComicInfo(work)}
          onToggleMonitoring={(work, monitored) => void handleToggleMonitoring(work, monitored)}
          onCheckUpdates={(work) => void handleCheckWorkUpdates(work)}
          onClose={() => setActiveWorkKey(null)}
        />
      ) : null}
    </div>
  );
}
