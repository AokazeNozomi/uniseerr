import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useCallback, useMemo, useRef, useState } from 'react';
import {
  ArrowDown,
  ArrowUp,
  ArrowUpDown,
  BookOpen,
  FileText,
  Languages,
  LayoutGrid,
  List,
  Music,
  RefreshCw,
  ScanSearch,
  Search,
  Subtitles,
  X,
} from 'lucide-react';
import {
  arrQueryKeys,
  Badge,
  ErrorBanner,
  formatActionError,
  runWithConcurrency,
  useBusyIds,
  useDebouncedValue,
  useToast,
} from '@uniseerr/arr-ui';
import { api, normalizeKeigoSubStatus } from '../api/client';
import type { KeigoSubStatus, LibraryWork } from '../api/types';
import {
  formatLrcLabel,
  LibraryWorkDrawer,
  SubtitleStatusIndicator,
  WorkCover,
  workKey,
} from './LibraryWorkDrawer';
import { WorkExtrasModal } from './WorkExtrasModal';

const SEARCH_DEBOUNCE_MS = 150;

type LibraryViewMode = 'table' | 'grid';
type SortColumn =
  | 'title'
  | 'workCode'
  | 'trackCount'
  | 'format'
  | 'lrcMode'
  | 'keigoSubStatus'
  | 'updatedAt';
type SortDirection = 'asc' | 'desc';
type WorkStatusFilter = 'all' | 'scripts' | 'extras' | 'lossless';
type SubtitleFilter = 'all' | KeigoSubStatus;
type RatingFilter = 'all' | 'safe' | 'adult';

function isLosslessFormat(format: string | null | undefined): boolean {
  if (!format) return false;
  const upper = format.trim().toUpperCase();
  return upper === 'FLAC' || upper === 'WAV' || upper === 'ALAC' || upper === 'APE';
}

function subtitleRank(status: KeigoSubStatus): number {
  switch (status) {
    case 'ready':
      return 5;
    case 'processing':
      return 4;
    case 'queued':
      return 3;
    case 'error':
      return 2;
    case 'none':
      return 1;
    case 'unavailable':
    default:
      return 0;
  }
}

export function LibraryView() {
  const queryClient = useQueryClient();
  const toast = useToast();
  const [viewMode, setViewMode] = useState<LibraryViewMode>('table');
  const [query, setQuery] = useState('');
  const debouncedQuery = useDebouncedValue(query, SEARCH_DEBOUNCE_MS);
  const [statusFilter, setStatusFilter] = useState<WorkStatusFilter>('all');
  const [subtitleFilter, setSubtitleFilter] = useState<SubtitleFilter>('all');
  const [ratingFilter, setRatingFilter] = useState<RatingFilter>('all');
  const [sortColumn, setSortColumn] = useState<SortColumn>('title');
  const [sortDirection, setSortDirection] = useState<SortDirection>('asc');

  const [bulkBusy, setBulkBusy] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const [selectedKeys, setSelectedKeys] = useState<ReadonlySet<string>>(() => new Set());
  const [failedCovers, setFailedCovers] = useState<ReadonlySet<string>>(() => new Set());
  const [detailWorkKey, setDetailWorkKey] = useState<string | null>(null);

  const [extrasModal, setExtrasModal] = useState<{ work: LibraryWork; sessionId: number } | null>(
    null,
  );
  const [extrasFeedback, setExtrasFeedback] = useState<{
    sessionId: number;
    error: string | null;
    notice: string | null;
  } | null>(null);
  const extrasCounterRef = useRef(0);
  const activeExtrasSessionRef = useRef<number | null>(null);

  const workActionsBusy = useBusyIds();
  const cbzExportBusy = useBusyIds();

  const libraryQuery = useQuery({
    queryKey: arrQueryKeys.library,
    queryFn: ({ signal }) => api.getLibrary(signal),
  });

  const works = useMemo(() => libraryQuery.data ?? [], [libraryQuery.data]);
  const loading = libraryQuery.isFetching;
  const error =
    actionError ??
    (libraryQuery.error ? formatActionError(libraryQuery.error, 'Failed to load library.') : null);

  const validKeys = useMemo(() => new Set(works.map(workKey)), [works]);
  const effectiveSelectedKeys = useMemo(() => {
    if (selectedKeys.size === 0) return selectedKeys;
    const next = new Set<string>();
    for (const key of selectedKeys) {
      if (validKeys.has(key)) next.add(key);
    }
    return next.size === selectedKeys.size ? selectedKeys : next;
  }, [selectedKeys, validKeys]);

  const extrasWork = extrasModal?.work ?? null;
  const extrasQuery = useQuery({
    queryKey: arrQueryKeys.workExtras(extrasWork?.id ?? '', extrasWork?.providerId),
    enabled: Boolean(extrasWork),
    queryFn: ({ signal }) =>
      api.getWorkExtras(extrasWork!.id, extrasWork!.providerId, signal),
  });

  const markCoverFailed = useCallback((key: string) => {
    setFailedCovers((current) => {
      if (current.has(key)) return current;
      const next = new Set(current);
      next.add(key);
      return next;
    });
  }, []);

  const refreshLibrary = useCallback(async () => {
    setFailedCovers(new Set());
    await queryClient.invalidateQueries({ queryKey: arrQueryKeys.library });
  }, [queryClient]);

  const scanMutation = useMutation({
    mutationFn: () => api.scanLibrary(),
    onMutate: () => setActionError(null),
    onSuccess: async (result) => {
      toast.success(
        `Rescanned library (${result.scannedWorks} work${result.scannedWorks === 1 ? '' : 's'}).`,
      );
      await refreshLibrary();
    },
    onError: (caught) => {
      const message = formatActionError(caught, 'Library scan failed.');
      setActionError(message);
      toast.error(message);
    },
  });

  const generateSubtitlesMutation = useMutation({
    mutationFn: (work: LibraryWork) => api.generateSubtitles(work.id, work.providerId),
  });

  const toggleLrcModeMutation = useMutation({
    mutationFn: ({ work, nextMode }: { work: LibraryWork; nextMode: 'en-only' | 'bilingual' }) =>
      api.setLrcMode(work.id, nextMode, work.providerId),
  });

  const exportCbzMutation = useMutation({
    mutationFn: ({ work }: { work: LibraryWork }) =>
      api.exportExtrasCbz(work.id, work.providerId),
  });

  async function handleGenerateSubtitles(work: LibraryWork) {
    const key = workKey(work);
    workActionsBusy.addBusyId(key);
    try {
      const result = await generateSubtitlesMutation.mutateAsync(work);
      const nextStatus: KeigoSubStatus =
        result.status && result.status.trim().length > 0
          ? normalizeKeigoSubStatus(result.status, 'queued')
          : 'queued';
      queryClient.setQueryData<LibraryWork[]>(arrQueryKeys.library, (current) =>
        (current ?? []).map((item) =>
          workKey(item) === key
            ? { ...item, keigoSubStatus: nextStatus, keigoSubError: null }
            : item,
        ),
      );
      toast.success(result.message ?? `Queued subtitle generation for "${work.title}".`);
    } catch (caught) {
      toast.error(formatActionError(caught, 'Failed to queue subtitle generation.'));
    } finally {
      workActionsBusy.removeBusyId(key);
    }
  }

  async function handleToggleLrcMode(work: LibraryWork) {
    const key = workKey(work);
    const nextMode: 'en-only' | 'bilingual' = work.lrcMode === 'bilingual' ? 'en-only' : 'bilingual';
    workActionsBusy.addBusyId(key);
    try {
      const result = await toggleLrcModeMutation.mutateAsync({ work, nextMode });
      queryClient.setQueryData<LibraryWork[]>(arrQueryKeys.library, (current) =>
        (current ?? []).map((item) =>
          workKey(item) === key ? { ...item, lrcMode: result.lrcMode ?? nextMode } : item,
        ),
      );
      toast.success(
        result.message ??
          `Switched "${work.title}" LRC mode to ${nextMode === 'bilingual' ? 'Bilingual' : 'English'}.`,
      );
    } catch (caught) {
      toast.error(formatActionError(caught, 'Failed to switch LRC mode.'));
    } finally {
      workActionsBusy.removeBusyId(key);
    }
  }

  async function handleBulkGenerateSubtitles() {
    const targets = works.filter((work) => effectiveSelectedKeys.has(workKey(work)));
    if (targets.length === 0 || bulkBusy) return;
    setBulkBusy(true);
    setActionError(null);
    const targetKeys = targets.map(workKey);
    for (const key of targetKeys) workActionsBusy.addBusyId(key);

    try {
      const settled = await runWithConcurrency(targets, 4, (work) =>
        api.generateSubtitles(work.id, work.providerId),
      );
      const statusUpdates = new Map<string, KeigoSubStatus>();
      const failedKeys = new Set<string>();
      settled.forEach((outcome, index) => {
        const key = targetKeys[index];
        if (outcome.status === 'fulfilled') {
          const nextStatus: KeigoSubStatus =
            outcome.value.status && outcome.value.status.trim().length > 0
              ? normalizeKeigoSubStatus(outcome.value.status, 'queued')
              : 'queued';
          statusUpdates.set(key, nextStatus);
        } else {
          failedKeys.add(key);
        }
      });

      if (statusUpdates.size > 0) {
        queryClient.setQueryData<LibraryWork[]>(arrQueryKeys.library, (current) =>
          (current ?? []).map((item) => {
            const next = statusUpdates.get(workKey(item));
            return next ? { ...item, keigoSubStatus: next, keigoSubError: null } : item;
          }),
        );
      }
      const succeeded = statusUpdates.size;
      const failed = failedKeys.size;
      const summary =
        failed === 0
          ? `Queued subtitles for ${succeeded} work${succeeded === 1 ? '' : 's'}.`
          : `Queued subtitles for ${succeeded} work${succeeded === 1 ? '' : 's'} (${failed} failed).`;
      if (failed === 0) {
        toast.success(summary);
      } else if (succeeded === 0) {
        toast.error(summary);
      } else {
        toast.warning(summary);
      }
      setSelectedKeys(failedKeys);
    } finally {
      for (const key of targetKeys) workActionsBusy.removeBusyId(key);
      setBulkBusy(false);
    }
  }

  async function handleBulkSwitchLrcMode() {
    const targets = works.filter((work) => effectiveSelectedKeys.has(workKey(work)));
    if (targets.length === 0 || bulkBusy) return;
    setBulkBusy(true);
    setActionError(null);
    const targetKeys = targets.map(workKey);
    for (const key of targetKeys) workActionsBusy.addBusyId(key);

    try {
      const settled = await runWithConcurrency(targets, 4, (work) => {
        const nextMode: 'en-only' | 'bilingual' =
          work.lrcMode === 'bilingual' ? 'en-only' : 'bilingual';
        return api
          .setLrcMode(work.id, nextMode, work.providerId)
          .then((result) => result.lrcMode ?? nextMode);
      });
      const modeUpdates = new Map<string, LibraryWork['lrcMode']>();
      const failedKeys = new Set<string>();
      settled.forEach((outcome, index) => {
        const key = targetKeys[index];
        if (outcome.status === 'fulfilled') {
          modeUpdates.set(key, outcome.value);
        } else {
          failedKeys.add(key);
        }
      });

      if (modeUpdates.size > 0) {
        queryClient.setQueryData<LibraryWork[]>(arrQueryKeys.library, (current) =>
          (current ?? []).map((item) => {
            const next = modeUpdates.get(workKey(item));
            return next ? { ...item, lrcMode: next } : item;
          }),
        );
      }
      const succeeded = modeUpdates.size;
      const failed = failedKeys.size;
      const summary =
        failed === 0
          ? `Switched LRC mode for ${succeeded} work${succeeded === 1 ? '' : 's'}.`
          : `Switched LRC mode for ${succeeded} work${succeeded === 1 ? '' : 's'} (${failed} failed).`;
      if (failed === 0) {
        toast.success(summary);
      } else if (succeeded === 0) {
        toast.error(summary);
      } else {
        toast.warning(summary);
      }
      setSelectedKeys(failedKeys);
    } finally {
      for (const key of targetKeys) workActionsBusy.removeBusyId(key);
      setBulkBusy(false);
    }
  }

  function openExtrasModal(work: LibraryWork) {
    extrasCounterRef.current += 1;
    const sessionId = extrasCounterRef.current;
    activeExtrasSessionRef.current = sessionId;
    setDetailWorkKey(null);
    setExtrasFeedback(null);
    setExtrasModal({ work, sessionId });
  }

  function closeExtrasModal() {
    activeExtrasSessionRef.current = null;
    setExtrasModal(null);
    setExtrasFeedback(null);
  }

  async function handleSaveCbzToDoujinshi(work: LibraryWork) {
    const key = workKey(work);
    if (!extrasModal || cbzExportBusy.isBusy(key)) {
      return;
    }
    const sessionId = extrasModal.sessionId;
    cbzExportBusy.addBusyId(key);
    setExtrasFeedback({ sessionId, error: null, notice: null });
    try {
      const result = await exportCbzMutation.mutateAsync({ work });
      if (activeExtrasSessionRef.current === sessionId) {
        setExtrasFeedback({
          sessionId,
          error: null,
          notice: result.message ?? `Saved CBZ for "${work.title}" to Doujinshi library.`,
        });
      }
    } catch (caught) {
      if (activeExtrasSessionRef.current === sessionId) {
        setExtrasFeedback({
          sessionId,
          error: formatActionError(caught, 'Failed to save CBZ to Doujinshi.'),
          notice: null,
        });
      }
    } finally {
      cbzExportBusy.removeBusyId(key);
    }
  }

  function toggleSort(column: SortColumn) {
    if (sortColumn === column) {
      setSortDirection((current) => (current === 'asc' ? 'desc' : 'asc'));
    } else {
      setSortColumn(column);
      setSortDirection(column === 'trackCount' || column === 'updatedAt' ? 'desc' : 'asc');
    }
  }

  function renderSortIcon(column: SortColumn) {
    if (sortColumn !== column) return <ArrowUpDown className="h-3.5 w-3.5 text-slate-600" />;
    return sortDirection === 'asc' ? (
      <ArrowUp className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    ) : (
      <ArrowDown className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    );
  }

  function toggleWorkSelected(key: string) {
    setSelectedKeys((current) => {
      const next = new Set<string>();
      for (const existingKey of current) {
        if (validKeys.has(existingKey)) next.add(existingKey);
      }
      if (next.has(key)) {
        next.delete(key);
      } else if (validKeys.has(key)) {
        next.add(key);
      }
      return next;
    });
  }

  const normalizedQuery = debouncedQuery.trim().toLowerCase();

  const visibleWorks = useMemo(() => {
    const filtered = works.filter((work) => {
      if (statusFilter === 'scripts' && !work.hasScripts) return false;
      if (statusFilter === 'extras' && work.extrasCount <= 0) return false;
      if (statusFilter === 'lossless' && !isLosslessFormat(work.format)) return false;
      if (subtitleFilter !== 'all' && work.keigoSubStatus !== subtitleFilter) return false;
      if (ratingFilter === 'safe' && work.isAdult) return false;
      if (ratingFilter === 'adult' && !work.isAdult) return false;
      if (!normalizedQuery) return true;
      return (
        work.title.toLowerCase().includes(normalizedQuery) ||
        (work.circle ?? '').toLowerCase().includes(normalizedQuery) ||
        (work.workCode ?? '').toLowerCase().includes(normalizedQuery) ||
        work.tags.some((tag) => tag.toLowerCase().includes(normalizedQuery))
      );
    });

    const multiplier = sortDirection === 'asc' ? 1 : -1;
    return [...filtered].sort((left, right) => {
      switch (sortColumn) {
        case 'workCode':
          return (left.workCode ?? '').localeCompare(right.workCode ?? '') * multiplier;
        case 'trackCount':
          return (left.trackCount - right.trackCount) * multiplier;
        case 'format':
          return (left.format ?? '').localeCompare(right.format ?? '') * multiplier;
        case 'lrcMode':
          return left.lrcMode.localeCompare(right.lrcMode) * multiplier;
        case 'keigoSubStatus':
          return (
            (subtitleRank(left.keigoSubStatus) - subtitleRank(right.keigoSubStatus)) * multiplier
          );
        case 'updatedAt':
          return (left.updatedAt ?? '').localeCompare(right.updatedAt ?? '') * multiplier;
        case 'title':
        default:
          return left.title.localeCompare(right.title) * multiplier;
      }
    });
  }, [normalizedQuery, ratingFilter, sortColumn, sortDirection, statusFilter, subtitleFilter, works]);

  const visibleKeys = useMemo(() => visibleWorks.map(workKey), [visibleWorks]);
  const selectedVisibleCount = useMemo(
    () => visibleKeys.filter((key) => effectiveSelectedKeys.has(key)).length,
    [effectiveSelectedKeys, visibleKeys],
  );
  const allVisibleSelected =
    visibleKeys.length > 0 && selectedVisibleCount === visibleKeys.length;
  const someVisibleSelected = selectedVisibleCount > 0 && !allVisibleSelected;

  function toggleSelectAllVisible() {
    setSelectedKeys((current) => {
      const next = new Set<string>();
      for (const existingKey of current) {
        if (validKeys.has(existingKey)) next.add(existingKey);
      }
      const allSelected =
        visibleKeys.length > 0 && visibleKeys.every((key) => next.has(key));
      if (allSelected) {
        for (const key of visibleKeys) next.delete(key);
      } else {
        for (const key of visibleKeys) next.add(key);
      }
      return next;
    });
  }

  const detailWork = useMemo(
    () => (detailWorkKey ? (works.find((work) => workKey(work) === detailWorkKey) ?? null) : null),
    [detailWorkKey, works],
  );

  const selectedCount = effectiveSelectedKeys.size;
  const activeExtrasError =
    extrasModal && extrasFeedback?.sessionId === extrasModal.sessionId && extrasFeedback.error
      ? extrasFeedback.error
      : extrasQuery.error
        ? formatActionError(extrasQuery.error, 'Failed to load extras.')
        : null;
  const activeExtrasNotice =
    extrasModal && extrasFeedback?.sessionId === extrasModal.sessionId
      ? extrasFeedback.notice
      : null;

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Library</h1>
        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={() => scanMutation.mutate()}
            disabled={scanMutation.isPending}
            className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-2 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
          >
            <ScanSearch className={`h-3.5 w-3.5 ${scanMutation.isPending ? 'animate-pulse' : ''}`} />
            {scanMutation.isPending ? 'Scanning…' : 'Rescan'}
          </button>
          <button
            type="button"
            onClick={() => {
              setActionError(null);
              setFailedCovers(new Set());
              void libraryQuery.refetch();
            }}
            disabled={loading}
            className="inline-flex items-center gap-1.5 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
          >
            <RefreshCw className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`} />
            Refresh
          </button>
        </div>
      </div>

      {error ? <ErrorBanner message={error} /> : null}

      <div className="flex flex-col gap-2.5 rounded-xl border border-[#1F2638] bg-[#111520] p-3 lg:flex-row lg:items-center">
        <div className="relative flex-1">
          <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
          <input
            type="search"
            aria-label="Filter library works"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
            placeholder="Filter by title, circle, code, or tag…"
            className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
          />
        </div>

        <div className="flex flex-wrap items-center gap-2">
          <select
            aria-label="Filter by work status"
            value={statusFilter}
            onChange={(event) => setStatusFilter(event.target.value as WorkStatusFilter)}
            className="rounded-lg border border-[#263049] bg-[#0B0D14] px-2.5 py-2 text-xs text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
          >
            <option value="all">All works</option>
            <option value="scripts">With scripts</option>
            <option value="extras">With extras</option>
            <option value="lossless">Lossless</option>
          </select>

          <select
            aria-label="Filter by subtitle state"
            value={subtitleFilter}
            onChange={(event) => setSubtitleFilter(event.target.value as SubtitleFilter)}
            className="rounded-lg border border-[#263049] bg-[#0B0D14] px-2.5 py-2 text-xs text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
          >
            <option value="all">All subtitles</option>
            <option value="ready">Ready</option>
            <option value="queued">Queued</option>
            <option value="processing">Processing</option>
            <option value="error">Error</option>
            <option value="none">Not generated</option>
            <option value="unavailable">Offline</option>
          </select>

          <select
            aria-label="Filter by content rating"
            value={ratingFilter}
            onChange={(event) => setRatingFilter(event.target.value as RatingFilter)}
            className="rounded-lg border border-[#263049] bg-[#0B0D14] px-2.5 py-2 text-xs text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
          >
            <option value="all">All ratings</option>
            <option value="safe">Safe</option>
            <option value="adult">18+</option>
          </select>

          <div
            role="group"
            aria-label="Library view mode"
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
        </div>
      </div>

      {selectedCount > 0 ? (
        <div
          role="region"
          aria-label="Bulk actions"
          className="flex flex-wrap items-center justify-between gap-3 rounded-xl border border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] px-4 py-2.5"
        >
          <span className="text-xs font-medium text-[var(--arr-accent-text)] tabular-nums">
            {selectedCount} selected
          </span>
          <div className="flex flex-wrap items-center gap-2">
            <button
              type="button"
              disabled={bulkBusy}
              onClick={() => void handleBulkGenerateSubtitles()}
              className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-1.5 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
            >
              <Subtitles className="h-3.5 w-3.5" />
              Generate Subtitles
            </button>
            <button
              type="button"
              disabled={bulkBusy}
              onClick={() => void handleBulkSwitchLrcMode()}
              className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A] disabled:opacity-50"
            >
              <Languages className="h-3.5 w-3.5" />
              Switch LRC Mode
            </button>
            <button
              type="button"
              disabled={bulkBusy}
              onClick={() => setSelectedKeys(new Set())}
              className="inline-flex items-center gap-1 rounded-lg px-2 py-1.5 text-xs font-medium text-slate-300 transition hover:bg-black/25 hover:text-white disabled:opacity-50"
            >
              <X className="h-3.5 w-3.5" />
              Clear
            </button>
          </div>
        </div>
      ) : null}

      {libraryQuery.isPending ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center text-sm text-slate-400">
          Loading library…
        </div>
      ) : visibleWorks.length === 0 ? (
        <div className="rounded-xl border border-[#1F2638] bg-[#111520] p-10 text-center">
          <Music className="mx-auto mb-3 h-8 w-8 text-slate-600" />
          <p className="text-sm font-medium text-slate-300">No library works found</p>
          <p className="mt-1 text-xs text-slate-500">
            {normalizedQuery ||
            statusFilter !== 'all' ||
            subtitleFilter !== 'all' ||
            ratingFilter !== 'all'
              ? 'Try clearing your active filters.'
              : 'Rescan or import audio works via Prowlarr or a trusted extension.'}
          </p>
        </div>
      ) : viewMode === 'table' ? (
        <div className="overflow-x-auto rounded-xl border border-[#1F2638] bg-[#111520]">
          <table className="w-full text-left text-sm">
            <thead className="border-b border-[#1F2638] text-[11px] uppercase tracking-wide text-slate-500">
              <tr>
                <th className="w-10 px-3 py-2.5">
                  <input
                    ref={(element) => {
                      if (element) {
                        element.indeterminate = someVisibleSelected;
                      }
                    }}
                    type="checkbox"
                    aria-label="Select all visible works"
                    checked={allVisibleSelected}
                    onChange={toggleSelectAllVisible}
                    className="h-4 w-4 rounded accent-[var(--arr-accent-500)]"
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
                  className="px-3 py-2.5 font-medium"
                  aria-sort={
                    sortColumn === 'workCode'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('workCode')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Code
                    {renderSortIcon('workCode')}
                  </button>
                </th>
                <th
                  className="px-3 py-2.5 font-medium"
                  aria-sort={
                    sortColumn === 'trackCount'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('trackCount')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Tracks
                    {renderSortIcon('trackCount')}
                  </button>
                </th>
                <th
                  className="px-3 py-2.5 font-medium"
                  aria-sort={
                    sortColumn === 'format'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('format')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Format
                    {renderSortIcon('format')}
                  </button>
                </th>
                <th
                  className="px-3 py-2.5 font-medium"
                  aria-sort={
                    sortColumn === 'lrcMode'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('lrcMode')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    LRC
                    {renderSortIcon('lrcMode')}
                  </button>
                </th>
                <th
                  className="px-3 py-2.5 font-medium"
                  aria-sort={
                    sortColumn === 'keigoSubStatus'
                      ? sortDirection === 'asc'
                        ? 'ascending'
                        : 'descending'
                      : 'none'
                  }
                >
                  <button
                    type="button"
                    onClick={() => toggleSort('keigoSubStatus')}
                    className="inline-flex items-center gap-1 hover:text-slate-200"
                  >
                    Subtitles
                    {renderSortIcon('keigoSubStatus')}
                  </button>
                </th>
                <th className="px-3 py-2.5 text-right font-medium">Actions</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-[#1A2030]">
              {visibleWorks.map((work) => {
                const key = workKey(work);
                const selected = effectiveSelectedKeys.has(key);
                const busy = workActionsBusy.isBusy(key);

                return (
                  <tr
                    key={key}
                    onClick={() => setDetailWorkKey(key)}
                    className="cursor-pointer transition hover:bg-[#151B2A]"
                  >
                    <td className="px-3 py-2" onClick={(event) => event.stopPropagation()}>
                      <input
                        type="checkbox"
                        aria-label={`Select ${work.title}`}
                        checked={selected}
                        onChange={() => toggleWorkSelected(key)}
                        className="h-4 w-4 rounded accent-[var(--arr-accent-500)]"
                      />
                    </td>
                    <td className="px-3 py-2">
                      <div className="flex items-center gap-3">
                        <WorkCover
                          work={work}
                          failed={failedCovers.has(key)}
                          onError={markCoverFailed}
                          className="h-10 w-13 rounded"
                          iconClassName="h-4 w-4"
                        />
                        <div className="min-w-0">
                          <div className="flex items-center gap-1.5">
                            <span className="truncate font-medium text-white">{work.title}</span>
                            {work.isAdult ? <Badge tone="rose">18+</Badge> : null}
                          </div>
                          {work.circle ? (
                            <p className="truncate text-xs text-slate-400">{work.circle}</p>
                          ) : null}
                        </div>
                      </div>
                    </td>
                    <td className="px-3 py-2">
                      {work.workCode ? (
                        <Badge tone="amber">{work.workCode}</Badge>
                      ) : (
                        <span className="text-xs text-slate-500">—</span>
                      )}
                    </td>
                    <td className="px-3 py-2 text-xs text-slate-300 tabular-nums">
                      <span>{work.trackCount}</span>
                      {work.hasScripts ? (
                        <FileText
                          aria-label="Has scripts"
                          className="ml-1.5 inline h-3.5 w-3.5 text-sky-400"
                        />
                      ) : null}
                    </td>
                    <td className="px-3 py-2">
                      {work.format ? (
                        <Badge>{work.format.toUpperCase()}</Badge>
                      ) : (
                        <span className="text-xs text-slate-500">—</span>
                      )}
                    </td>
                    <td className="px-3 py-2 text-xs text-slate-300">
                      {formatLrcLabel(work.lrcMode)}
                    </td>
                    <td className="px-3 py-2">
                      <SubtitleStatusIndicator
                        status={work.keigoSubStatus}
                        error={work.keigoSubError}
                      />
                    </td>
                    <td
                      className="px-3 py-2 text-right"
                      onClick={(event) => event.stopPropagation()}
                    >
                      <div className="inline-flex items-center gap-1">
                        <button
                          type="button"
                          disabled={busy}
                          onClick={() => void handleGenerateSubtitles(work)}
                          aria-label={`Generate subtitles for ${work.title}`}
                          title="Generate Subtitles"
                          className="rounded-md border border-[var(--arr-accent-border)] bg-[var(--arr-accent-soft)] p-1.5 text-[var(--arr-accent-text)] transition hover:brightness-110 disabled:opacity-50"
                        >
                          <Subtitles className="h-3.5 w-3.5" />
                        </button>
                        <button
                          type="button"
                          onClick={() => openExtrasModal(work)}
                          aria-label={`Extras for ${work.title}`}
                          title="Extras"
                          className="rounded-md border border-[#263049] bg-[#141926] p-1.5 text-slate-200 transition hover:bg-[#1C2336]"
                        >
                          <BookOpen className="h-3.5 w-3.5" />
                        </button>
                      </div>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      ) : (
        <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4">
          {visibleWorks.map((work) => {
            const key = workKey(work);
            const selected = effectiveSelectedKeys.has(key);

            return (
              <article
                key={key}
                onClick={() => setDetailWorkKey(key)}
                className="group flex cursor-pointer flex-col overflow-hidden rounded-xl border border-[#1F2638] bg-[#111520] transition hover:border-[var(--arr-accent-border)]"
              >
                <div className="relative aspect-[4/3] w-full overflow-hidden bg-[#0B0D14]">
                  <WorkCover
                    work={work}
                    failed={failedCovers.has(key)}
                    onError={markCoverFailed}
                    className="h-full w-full transition duration-200 group-hover:scale-[1.02]"
                    iconClassName="h-8 w-8"
                  />
                  <div
                    className="absolute top-2 left-2"
                    onClick={(event) => event.stopPropagation()}
                  >
                    <input
                      type="checkbox"
                      aria-label={`Select ${work.title}`}
                      checked={selected}
                      onChange={() => toggleWorkSelected(key)}
                      className="h-4 w-4 rounded accent-[var(--arr-accent-500)]"
                    />
                  </div>
                </div>

                <div className="flex flex-1 flex-col gap-2 p-3.5">
                  <div className="flex flex-wrap items-center gap-1.5">
                    {work.workCode ? <Badge tone="amber">{work.workCode}</Badge> : null}
                    {work.format ? <Badge>{work.format.toUpperCase()}</Badge> : null}
                    {work.isAdult ? <Badge tone="rose">18+</Badge> : null}
                  </div>
                  <h2 className="line-clamp-2 text-sm font-semibold text-white">{work.title}</h2>
                  {work.circle ? (
                    <p className="truncate text-xs text-slate-400">{work.circle}</p>
                  ) : null}
                  <div className="mt-auto flex items-center justify-between border-t border-[#1A2030] pt-2 text-xs text-slate-400">
                    <span className="tabular-nums">{work.trackCount} tracks</span>
                    <SubtitleStatusIndicator
                      status={work.keigoSubStatus}
                      error={work.keigoSubError}
                    />
                  </div>
                </div>
              </article>
            );
          })}
        </div>
      )}

      {detailWork ? (
        <LibraryWorkDrawer
          work={detailWork}
          busy={workActionsBusy.isBusy(workKey(detailWork))}
          coverFailed={failedCovers.has(workKey(detailWork))}
          onCoverError={markCoverFailed}
          onGenerateSubtitles={(work) => void handleGenerateSubtitles(work)}
          onToggleLrcMode={(work) => void handleToggleLrcMode(work)}
          onOpenExtras={openExtrasModal}
          onClose={() => setDetailWorkKey(null)}
        />
      ) : null}

      {extrasModal ? (
        <WorkExtrasModal
          key={extrasModal.sessionId}
          work={extrasModal.work}
          extras={extrasQuery.data ?? null}
          loading={extrasQuery.isPending}
          error={activeExtrasError}
          notice={activeExtrasNotice}
          savingCbz={cbzExportBusy.isBusy(workKey(extrasModal.work))}
          onClose={closeExtrasModal}
          onSaveCbz={(work) => void handleSaveCbzToDoujinshi(work)}
        />
      ) : null}
    </div>
  );
}
