import { useCallback, useEffect, useMemo, useState } from 'react';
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
  Sparkles,
  Subtitles,
  X,
} from 'lucide-react';
import {
  api,
  ApiError,
  isSafeHttpOrRelativeUrl,
  normalizeKeigoSubStatus,
} from '../api/client';
import type { KeigoSubStatus, LibraryWork, WorkExtrasResponse } from '../api/types';
import {
  Badge,
  ErrorBanner,
  isAbortError,
  NoticeBanner,
  SlideOverDrawer,
  useBusyIds,
  useDebouncedValue,
  useLatestRequest,
  useToast,
  type BadgeTone,
} from '@uniseerr/arr-ui';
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

function workKey(work: Pick<LibraryWork, 'providerId' | 'id'>): string {
  return `${work.providerId}:${work.id}`;
}

function formatLrcLabel(mode: LibraryWork['lrcMode']): string {
  if (mode === 'bilingual') return 'Bilingual';
  if (mode === 'en-only') return 'EN';
  if (mode === 'ja') return 'JA';
  return '—';
}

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

function SubtitleStatusIndicator({
  status,
  error,
}: {
  status: KeigoSubStatus;
  error?: string | null;
}) {
  if (status === 'unavailable' || status === 'none') {
    const tooltip =
      status === 'unavailable'
        ? 'Subtitle service offline or unconfigured'
        : 'Subtitles not generated';
    return (
      <span className="text-xs text-slate-500" title={tooltip} aria-label={tooltip}>
        —
      </span>
    );
  }
  const map: Record<Exclude<KeigoSubStatus, 'unavailable' | 'none'>, { label: string; tone: BadgeTone }> = {
    ready: { label: 'Ready', tone: 'emerald' },
    queued: { label: 'Queued', tone: 'amber' },
    processing: { label: 'Processing', tone: 'sky' },
    error: { label: 'Error', tone: 'rose' },
  };
  const info = map[status];
  return (
    <Badge tone={info.tone} title={error ?? undefined}>
      {status === 'ready' ? <Sparkles className="h-3 w-3" /> : null}
      {info.label}
    </Badge>
  );
}

function WorkCover({
  work,
  failed,
  onError,
  className,
  iconClassName = 'h-5 w-5',
}: {
  work: LibraryWork;
  failed: boolean;
  onError: (key: string) => void;
  className: string;
  iconClassName?: string;
}) {
  const safeUrl =
    !failed && isSafeHttpOrRelativeUrl(work.coverUrl) ? work.coverUrl : null;
  if (safeUrl) {
    return (
      <img
        src={safeUrl}
        alt={work.title}
        loading="lazy"
        onError={() => onError(workKey(work))}
        className={`shrink-0 object-cover ${className}`}
      />
    );
  }
  return (
    <div
      aria-label={`${work.title} audio placeholder`}
      className={`flex shrink-0 items-center justify-center bg-[#0B0D14] text-amber-400/65 ring-1 ring-[#232B40] ${className}`}
    >
      <Music className={iconClassName} />
    </div>
  );
}

export interface LibraryViewProps {
  onWorksLoaded?: (works: readonly LibraryWork[]) => void;
}

export function LibraryView({ onWorksLoaded }: LibraryViewProps = {}) {
  const toast = useToast();
  const [works, setWorks] = useState<LibraryWork[]>([]);
  const [viewMode, setViewMode] = useState<LibraryViewMode>('table');
  const [query, setQuery] = useState('');
  const debouncedQuery = useDebouncedValue(query, SEARCH_DEBOUNCE_MS);
  const [statusFilter, setStatusFilter] = useState<WorkStatusFilter>('all');
  const [subtitleFilter, setSubtitleFilter] = useState<SubtitleFilter>('all');
  const [ratingFilter, setRatingFilter] = useState<RatingFilter>('all');
  const [sortColumn, setSortColumn] = useState<SortColumn>('title');
  const [sortDirection, setSortDirection] = useState<SortDirection>('asc');

  const [loading, setLoading] = useState(true);
  const [scanning, setScanning] = useState(false);
  const [bulkBusy, setBulkBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const [selectedKeys, setSelectedKeys] = useState<ReadonlySet<string>>(() => new Set());
  const [failedCovers, setFailedCovers] = useState<ReadonlySet<string>>(() => new Set());
  const [detailWorkKey, setDetailWorkKey] = useState<string | null>(null);

  const workActionsBusy = useBusyIds();
  const cbzExportBusy = useBusyIds();
  const loadRequest = useLatestRequest();
  const extrasModalRequest = useLatestRequest();

  const [extrasWork, setExtrasWork] = useState<LibraryWork | null>(null);
  const [extras, setExtras] = useState<WorkExtrasResponse | null>(null);
  const [extrasLoading, setExtrasLoading] = useState(false);
  const [extrasError, setExtrasError] = useState<string | null>(null);
  const [extrasNotice, setExtrasNotice] = useState<string | null>(null);

  const loadLibrary = useCallback(async () => {
    const handle = loadRequest.begin();
    setLoading(true);
    setError(null);
    try {
      const items = await api.getLibrary();
      if (!handle.isCurrent()) return;
      setWorks(items);
      setFailedCovers(new Set());
      onWorksLoaded?.(items);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(caught instanceof ApiError ? caught.message : 'Failed to load library.');
    } finally {
      if (handle.isCurrent()) {
        setLoading(false);
      }
    }
  }, [loadRequest, onWorksLoaded]);

  useEffect(() => {
    void loadLibrary();
  }, [loadLibrary]);

  function markCoverFailed(key: string) {
    setFailedCovers((current) => {
      if (current.has(key)) return current;
      const next = new Set(current);
      next.add(key);
      return next;
    });
  }

  async function handleRescan() {
    if (scanning) return;
    setScanning(true);
    setError(null);
    setNotice(null);
    try {
      const result = await api.scanLibrary();
      const message = `Rescanned library (${result.scannedWorks} work${result.scannedWorks === 1 ? '' : 's'}).`;
      setNotice(message);
      toast.success(message);
      await loadLibrary();
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Library scan failed.';
      setError(message);
      toast.error(message);
    } finally {
      setScanning(false);
    }
  }

  async function handleGenerateSubtitles(work: LibraryWork) {
    const key = workKey(work);
    workActionsBusy.addBusyId(key);
    setError(null);
    setNotice(null);
    try {
      const result = await api.generateSubtitles(work.id, work.providerId);
      const nextStatus: KeigoSubStatus =
        result.status && result.status.trim().length > 0
          ? normalizeKeigoSubStatus(result.status, 'queued')
          : 'queued';
      setWorks((current) =>
        current.map((item) =>
          workKey(item) === key
            ? { ...item, keigoSubStatus: nextStatus, keigoSubError: null }
            : item,
        ),
      );
      const message = result.message ?? `Queued subtitle generation for "${work.title}".`;
      setNotice(message);
      toast.success(message);
    } catch (caught) {
      const message =
        caught instanceof ApiError ? caught.message : 'Failed to queue subtitle generation.';
      setError(message);
      toast.error(message);
    } finally {
      workActionsBusy.removeBusyId(key);
    }
  }

  async function handleToggleLrcMode(work: LibraryWork) {
    const key = workKey(work);
    const nextMode: 'en-only' | 'bilingual' = work.lrcMode === 'bilingual' ? 'en-only' : 'bilingual';
    workActionsBusy.addBusyId(key);
    setError(null);
    setNotice(null);
    try {
      const result = await api.setLrcMode(work.id, nextMode, work.providerId);
      setWorks((current) =>
        current.map((item) =>
          workKey(item) === key ? { ...item, lrcMode: result.lrcMode ?? nextMode } : item,
        ),
      );
      const message =
        result.message ??
        `Switched "${work.title}" LRC mode to ${nextMode === 'bilingual' ? 'Bilingual' : 'English'}.`;
      setNotice(message);
      toast.success(message);
    } catch (caught) {
      const message = caught instanceof ApiError ? caught.message : 'Failed to switch LRC mode.';
      setError(message);
      toast.error(message);
    } finally {
      workActionsBusy.removeBusyId(key);
    }
  }

  async function handleBulkGenerateSubtitles() {
    const targets = works.filter((work) => selectedKeys.has(workKey(work)));
    if (targets.length === 0 || bulkBusy) return;
    setBulkBusy(true);
    setError(null);
    setNotice(null);
    let succeeded = 0;
    let failed = 0;
    const statusUpdates = new Map<string, KeigoSubStatus>();

    for (const work of targets) {
      const key = workKey(work);
      try {
        const result = await api.generateSubtitles(work.id, work.providerId);
        const nextStatus: KeigoSubStatus =
          result.status && result.status.trim().length > 0
            ? normalizeKeigoSubStatus(result.status, 'queued')
            : 'queued';
        statusUpdates.set(key, nextStatus);
        succeeded += 1;
      } catch {
        failed += 1;
      }
    }

    if (statusUpdates.size > 0) {
      setWorks((current) =>
        current.map((item) => {
          const next = statusUpdates.get(workKey(item));
          return next ? { ...item, keigoSubStatus: next, keigoSubError: null } : item;
        }),
      );
    }
    const summary =
      failed === 0
        ? `Queued subtitles for ${succeeded} work${succeeded === 1 ? '' : 's'}.`
        : `Queued subtitles for ${succeeded} work${succeeded === 1 ? '' : 's'} (${failed} failed).`;
    setNotice(summary);
    if (failed === 0) {
      toast.success(summary);
    } else if (succeeded === 0) {
      toast.error(summary);
    } else {
      toast.warning(summary);
    }
    setSelectedKeys(new Set());
    setBulkBusy(false);
  }

  async function handleBulkSwitchLrcMode() {
    const targets = works.filter((work) => selectedKeys.has(workKey(work)));
    if (targets.length === 0 || bulkBusy) return;
    setBulkBusy(true);
    setError(null);
    setNotice(null);
    let succeeded = 0;
    let failed = 0;
    const modeUpdates = new Map<string, LibraryWork['lrcMode']>();

    for (const work of targets) {
      const key = workKey(work);
      const nextMode: 'en-only' | 'bilingual' =
        work.lrcMode === 'bilingual' ? 'en-only' : 'bilingual';
      try {
        const result = await api.setLrcMode(work.id, nextMode, work.providerId);
        modeUpdates.set(key, result.lrcMode ?? nextMode);
        succeeded += 1;
      } catch {
        failed += 1;
      }
    }

    if (modeUpdates.size > 0) {
      setWorks((current) =>
        current.map((item) => {
          const next = modeUpdates.get(workKey(item));
          return next ? { ...item, lrcMode: next } : item;
        }),
      );
    }
    const summary =
      failed === 0
        ? `Switched LRC mode for ${succeeded} work${succeeded === 1 ? '' : 's'}.`
        : `Switched LRC mode for ${succeeded} work${succeeded === 1 ? '' : 's'} (${failed} failed).`;
    setNotice(summary);
    if (failed === 0) {
      toast.success(summary);
    } else if (succeeded === 0) {
      toast.error(summary);
    } else {
      toast.warning(summary);
    }
    setSelectedKeys(new Set());
    setBulkBusy(false);
  }

  async function openExtrasModal(work: LibraryWork) {
    const handle = extrasModalRequest.begin();
    setDetailWorkKey(null);
    setExtrasWork(work);
    setExtras(null);
    setExtrasError(null);
    setExtrasNotice(null);
    setExtrasLoading(true);
    try {
      const data = await api.getWorkExtras(work.id, work.providerId);
      if (handle.isCurrent()) {
        setExtras(data);
      }
    } catch (caught) {
      if (handle.isCurrent() && !isAbortError(caught)) {
        setExtrasError(caught instanceof ApiError ? caught.message : 'Failed to load extras.');
      }
    } finally {
      if (handle.isCurrent()) {
        setExtrasLoading(false);
      }
    }
  }

  function closeExtrasModal() {
    extrasModalRequest.cancel();
    setExtrasWork(null);
    setExtras(null);
    setExtrasError(null);
    setExtrasNotice(null);
    setExtrasLoading(false);
  }

  async function handleSaveCbzToDoujinshi(work: LibraryWork) {
    const key = workKey(work);
    if (cbzExportBusy.isBusy(key)) {
      return;
    }
    const modalGeneration = extrasModalRequest.begin().id;
    cbzExportBusy.addBusyId(key);
    setExtrasError(null);
    setExtrasNotice(null);
    try {
      const result = await api.exportExtrasCbz(work.id, work.providerId);
      if (extrasModalRequest.isCurrent(modalGeneration)) {
        setExtrasNotice(
          result.message ?? `Saved CBZ for "${work.title}" to Doujinshi library.`,
        );
      }
    } catch (caught) {
      if (extrasModalRequest.isCurrent(modalGeneration)) {
        setExtrasError(
          caught instanceof ApiError ? caught.message : 'Failed to save CBZ to Doujinshi.',
        );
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
      const next = new Set(current);
      if (next.has(key)) {
        next.delete(key);
      } else {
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
          return (subtitleRank(left.keigoSubStatus) - subtitleRank(right.keigoSubStatus)) * multiplier;
        case 'updatedAt':
          return (left.updatedAt ?? '').localeCompare(right.updatedAt ?? '') * multiplier;
        case 'title':
        default:
          return left.title.localeCompare(right.title) * multiplier;
      }
    });
  }, [normalizedQuery, ratingFilter, sortColumn, sortDirection, statusFilter, subtitleFilter, works]);

  const allVisibleSelected =
    visibleWorks.length > 0 && visibleWorks.every((work) => selectedKeys.has(workKey(work)));

  function toggleSelectAllVisible() {
    setSelectedKeys((current) => {
      const next = new Set(current);
      if (allVisibleSelected) {
        for (const work of visibleWorks) {
          next.delete(workKey(work));
        }
      } else {
        for (const work of visibleWorks) {
          next.add(workKey(work));
        }
      }
      return next;
    });
  }

  const detailWork = useMemo(
    () => (detailWorkKey ? (works.find((work) => workKey(work) === detailWorkKey) ?? null) : null),
    [detailWorkKey, works],
  );

  const selectedCount = selectedKeys.size;

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Library</h1>
        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={() => void handleRescan()}
            disabled={scanning}
            className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-2 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
          >
            <ScanSearch className={`h-3.5 w-3.5 ${scanning ? 'animate-pulse' : ''}`} />
            {scanning ? 'Scanning…' : 'Rescan'}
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
      {notice ? <NoticeBanner message={notice} /> : null}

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
              onClick={() => setSelectedKeys(new Set())}
              className="inline-flex items-center gap-1 rounded-lg px-2 py-1.5 text-xs font-medium text-slate-300 transition hover:bg-black/25 hover:text-white"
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
          <Music className="mx-auto mb-3 h-8 w-8 text-slate-600" />
          <p className="text-sm font-medium text-slate-300">No library works found</p>
          <p className="mt-1 text-xs text-slate-500">
            {normalizedQuery || statusFilter !== 'all' || subtitleFilter !== 'all' || ratingFilter !== 'all'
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
                    type="checkbox"
                    aria-label="Select all visible works"
                    checked={allVisibleSelected}
                    onChange={toggleSelectAllVisible}
                    className="h-4 w-4 rounded accent-amber-500"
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
                const selected = selectedKeys.has(key);
                const busy = workActionsBusy.isBusy(key);

                return (
                  <tr
                    key={key}
                    onClick={() => setDetailWorkKey(key)}
                    className="cursor-pointer transition hover:bg-[#151B2A]"
                  >
                    <td
                      className="px-3 py-2"
                      onClick={(event) => event.stopPropagation()}
                    >
                      <input
                        type="checkbox"
                        aria-label={`Select ${work.title}`}
                        checked={selected}
                        onChange={() => toggleWorkSelected(key)}
                        className="h-4 w-4 rounded accent-amber-500"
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
                            <span className="truncate font-medium text-white">
                              {work.title}
                            </span>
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
                          onClick={() => void openExtrasModal(work)}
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
            const selected = selectedKeys.has(key);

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
                      className="h-4 w-4 rounded accent-amber-500"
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
        <SlideOverDrawer
          title={detailWork.title}
          subtitle={detailWork.circle ?? undefined}
          onClose={() => setDetailWorkKey(null)}
        >
          <div className="space-y-5">
            <div className="aspect-[4/3] w-full overflow-hidden rounded-xl border border-[#1F2638] bg-[#0B0D14]">
              <WorkCover
                work={detailWork}
                failed={failedCovers.has(workKey(detailWork))}
                onError={markCoverFailed}
                className="h-full w-full"
                iconClassName="h-10 w-10"
              />
            </div>

            <div className="flex flex-wrap items-center gap-1.5">
              {detailWork.workCode ? <Badge tone="amber">{detailWork.workCode}</Badge> : null}
              {detailWork.format ? <Badge>{detailWork.format.toUpperCase()}</Badge> : null}
              {detailWork.isAdult ? <Badge tone="rose">18+</Badge> : null}
              <SubtitleStatusIndicator
                status={detailWork.keigoSubStatus}
                error={detailWork.keigoSubError}
              />
            </div>

            {detailWork.keigoSubError ? (
              <ErrorBanner message={detailWork.keigoSubError} />
            ) : null}

            <div className="flex flex-wrap gap-2">
              <button
                type="button"
                disabled={workActionsBusy.isBusy(workKey(detailWork))}
                onClick={() => void handleGenerateSubtitles(detailWork)}
                className="inline-flex items-center gap-1.5 rounded-lg bg-[var(--arr-accent-btn-bg)] px-3 py-2 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
              >
                <Subtitles className="h-3.5 w-3.5" />
                Generate Subtitles
              </button>
              <button
                type="button"
                disabled={workActionsBusy.isBusy(workKey(detailWork))}
                onClick={() => void handleToggleLrcMode(detailWork)}
                className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A] disabled:opacity-50"
              >
                <Languages className="h-3.5 w-3.5" />
                {detailWork.lrcMode === 'bilingual' ? 'Switch to EN LRC' : 'Switch to Bilingual LRC'}
              </button>
              <button
                type="button"
                onClick={() => void openExtrasModal(detailWork)}
                className="inline-flex items-center gap-1.5 rounded-lg border border-[#2A3550] bg-[#161C2B] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#1E263A]"
              >
                <BookOpen className="h-3.5 w-3.5" />
                Extras ({detailWork.extrasCount})
              </button>
            </div>

            <dl className="grid grid-cols-2 gap-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5 text-xs">
              <div>
                <dt className="text-slate-500">Tracks</dt>
                <dd className="mt-0.5 font-medium text-slate-100 tabular-nums">
                  {detailWork.trackCount}
                </dd>
              </div>
              <div>
                <dt className="text-slate-500">Scripts</dt>
                <dd className="mt-0.5 font-medium text-slate-100">
                  {detailWork.hasScripts ? 'Available' : 'None'}
                </dd>
              </div>
              <div>
                <dt className="text-slate-500">Extras</dt>
                <dd className="mt-0.5 font-medium text-slate-100 tabular-nums">
                  {detailWork.extrasCount}
                </dd>
              </div>
              <div>
                <dt className="text-slate-500">LRC Mode</dt>
                <dd className="mt-0.5 font-medium text-slate-100">
                  {formatLrcLabel(detailWork.lrcMode)}
                </dd>
              </div>
            </dl>

            {detailWork.voiceActors && detailWork.voiceActors.length > 0 ? (
              <div>
                <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-500">
                  Voice Actors
                </h3>
                <div className="mt-2 flex flex-wrap gap-1.5">
                  {detailWork.voiceActors.map((actor) => (
                    <Badge key={actor} tone="sky">
                      {actor}
                    </Badge>
                  ))}
                </div>
              </div>
            ) : null}

            {detailWork.tags.length > 0 ? (
              <div>
                <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-500">
                  Tags
                </h3>
                <div className="mt-2 flex flex-wrap gap-1.5">
                  {detailWork.tags.map((tag) => (
                    <Badge key={tag}>{tag}</Badge>
                  ))}
                </div>
              </div>
            ) : null}

            <div>
              <h3 className="text-xs font-semibold uppercase tracking-wide text-slate-500">
                Canonical IDs
              </h3>
              <dl className="mt-2 space-y-1.5 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3 font-mono text-xs">
                <div className="flex justify-between gap-3">
                  <dt className="text-slate-500">provider</dt>
                  <dd className="truncate text-slate-200">{detailWork.providerId}</dd>
                </div>
                <div className="flex justify-between gap-3">
                  <dt className="text-slate-500">externalId</dt>
                  <dd className="truncate text-slate-200">{detailWork.id}</dd>
                </div>
                {Object.entries(detailWork.canonicalIds ?? {}).map(([idKey, idValue]) => (
                  <div key={idKey} className="flex justify-between gap-3">
                    <dt className="text-slate-500">{idKey}</dt>
                    <dd className="truncate text-slate-200">{idValue}</dd>
                  </div>
                ))}
              </dl>
            </div>
          </div>
        </SlideOverDrawer>
      ) : null}

      {extrasWork ? (
        <WorkExtrasModal
          work={extrasWork}
          extras={extras}
          loading={extrasLoading}
          error={extrasError}
          notice={extrasNotice}
          savingCbz={cbzExportBusy.isBusy(workKey(extrasWork))}
          onClose={closeExtrasModal}
          onSaveCbz={(work) => void handleSaveCbzToDoujinshi(work)}
        />
      ) : null}
    </div>
  );
}
