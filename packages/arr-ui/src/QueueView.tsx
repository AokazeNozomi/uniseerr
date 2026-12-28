import { useCallback, useEffect, useMemo, useState, type FormEvent } from 'react';
import {
  Activity,
  ArrowDown,
  ArrowUp,
  ArrowUpDown,
  Download,
  RefreshCw,
  Search,
  Trash2,
} from 'lucide-react';
import { isAbortError, useBusyIds, useDebouncedValue, useLatestRequest } from './async';
import { ApiError, formatBytes } from './http';
import { useAppRoute } from './router';
import { useToast } from './Toast';
import { Badge, ErrorBanner, type BadgeTone } from './ui';

export interface ArrQueueJob {
  id: string;
  title: string;
  kind: string;
  status: string;
  mediaKey?: string | null;
  progress?: number | null;
  message?: string | null;
}

export interface ArrMediaRequest {
  id: string;
  title: string;
  source?: string | null;
  workCode?: string | null;
  status: string;
  error?: string | null;
}

export interface ArrReleaseSearchResult {
  id: string;
  indexerId: number;
  title: string;
  indexer: string;
  protocol: string;
  sizeBytes: number;
  seeders?: number | null;
  downloadUrl?: string | null;
}

export interface ArrCreateRequestInput {
  externalId: string;
  title: string;
  requestedBy: string;
  sourceUrl?: string | null;
  releaseOverride: { guid: string; indexerId: number };
}

export type QueueTab = 'active' | 'history' | 'search';
type ReleaseSortColumn = 'title' | 'indexer' | 'sizeBytes' | 'protocol' | 'seeders';

const QUEUE_POLL_INTERVAL_MS = 3000;
const SEARCH_DEBOUNCE_MS = 150;
const WORK_CODE_PATTERN = /(?<![A-Za-z0-9])([RBV]J\d{6,8})(?![A-Za-z0-9])/i;
const TERMINAL_STATUSES = new Set([
  'cancelled',
  'canceled',
  'completed',
  'done',
  'error',
  'failed',
  'ready',
]);

function isTerminalStatus(status: string): boolean {
  return TERMINAL_STATUSES.has(status.trim().toLowerCase());
}

function parseQueueTab(raw: string | null): QueueTab {
  if (raw === 'history' || raw === 'search' || raw === 'active') {
    return raw;
  }
  return 'active';
}

function extractWorkCode(title: string): string | null {
  const match = WORK_CODE_PATTERN.exec(title);
  return match ? match[1].toUpperCase() : null;
}

function jobTone(status: string): BadgeTone {
  switch (status.trim().toLowerCase()) {
    case 'completed':
    case 'done':
    case 'ready':
      return 'emerald';
    case 'running':
    case 'downloading':
    case 'processing':
      return 'sky';
    case 'queued':
    case 'pending':
      return 'amber';
    case 'failed':
    case 'error':
      return 'rose';
    default:
      return 'neutral';
  }
}

export interface ArrQueueViewProps {
  username?: string | null;
  subtitle?: string;
  searchDescription?: string;
  searchPlaceholder: string;
  grabLabel: string;
  getQueue: () => Promise<ArrQueueJob[]>;
  getRequests: () => Promise<ArrMediaRequest[]>;
  cancelRequest: (requestId: string) => Promise<ArrMediaRequest>;
  searchReleases: (query: string) => Promise<ArrReleaseSearchResult[]>;
  createRequest: (input: ArrCreateRequestInput) => Promise<ArrMediaRequest>;
}

export function ArrQueueView({
  username,
  searchPlaceholder,
  grabLabel,
  getQueue,
  getRequests,
  cancelRequest,
  searchReleases,
  createRequest,
}: ArrQueueViewProps) {
  const toast = useToast();
  const { searchParams, updateParams } = useAppRoute();
  const activeTab = parseQueueTab(searchParams.get('tab'));

  const [jobs, setJobs] = useState<ArrQueueJob[]>([]);
  const [requests, setRequests] = useState<ArrMediaRequest[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [filterQuery, setFilterQuery] = useState('');
  const [statusFilter, setStatusFilter] = useState('all');
  const debouncedFilterQuery = useDebouncedValue(filterQuery, SEARCH_DEBOUNCE_MS);

  const [searchQuery, setSearchQuery] = useState('');
  const [searching, setSearching] = useState(false);
  const [searchResults, setSearchResults] = useState<ArrReleaseSearchResult[] | null>(null);
  const [releaseFilter, setReleaseFilter] = useState('');
  const [protocolFilter, setProtocolFilter] = useState('all');
  const [sortColumn, setSortColumn] = useState<ReleaseSortColumn>('sizeBytes');
  const [sortDirection, setSortDirection] = useState<'asc' | 'desc'>('desc');
  const debouncedReleaseFilter = useDebouncedValue(releaseFilter, SEARCH_DEBOUNCE_MS);

  const { addBusyId, removeBusyId, isBusy } = useBusyIds();
  const dataRequest = useLatestRequest();
  const searchRequest = useLatestRequest();

  const loadData = useCallback(
    async (options?: { silent?: boolean }) => {
      const handle = dataRequest.begin();
      if (!options?.silent) {
        setLoading(true);
        setError(null);
      }
      try {
        const [queueItems, requestItems] = await Promise.all([getQueue(), getRequests()]);
        if (!handle.isCurrent()) return;
        setJobs(queueItems);
        setRequests(requestItems);
      } catch (caught) {
        if (!handle.isCurrent() || isAbortError(caught)) return;
        if (!options?.silent) {
          setError(
            caught instanceof ApiError ? caught.message : 'Failed to load queue and requests.',
          );
        }
      } finally {
        if (handle.isCurrent()) {
          setLoading(false);
        }
      }
    },
    [dataRequest, getQueue, getRequests],
  );

  useEffect(() => {
    void loadData();
  }, [loadData]);

  const activeJobs = useMemo(
    () => jobs.filter((job) => !isTerminalStatus(job.status)),
    [jobs],
  );
  const activeRequests = useMemo(
    () => requests.filter((request) => !isTerminalStatus(request.status)),
    [requests],
  );
  const hasActiveItems = activeJobs.length > 0 || activeRequests.length > 0;

  useEffect(() => {
    if (!hasActiveItems) return;

    const intervalId = window.setInterval(() => {
      if (document.visibilityState === 'visible') {
        void loadData({ silent: true });
      }
    }, QUEUE_POLL_INTERVAL_MS);

    const handleVisibilityChange = () => {
      if (document.visibilityState === 'visible') {
        void loadData({ silent: true });
      }
    };
    document.addEventListener('visibilitychange', handleVisibilityChange);

    return () => {
      window.clearInterval(intervalId);
      document.removeEventListener('visibilitychange', handleVisibilityChange);
    };
  }, [hasActiveItems, loadData]);

  async function handleCancelRequest(request: ArrMediaRequest) {
    addBusyId(request.id);
    try {
      const updated = await cancelRequest(request.id);
      setRequests((current) =>
        current.map((item) => (item.id === request.id ? updated : item)),
      );
      toast.success(`Cancelled "${request.title}".`);
      await loadData({ silent: true });
    } catch (caught) {
      toast.error(caught instanceof ApiError ? caught.message : 'Failed to cancel request.');
    } finally {
      removeBusyId(request.id);
    }
  }

  async function handleSearch(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const trimmed = searchQuery.trim();
    if (!trimmed) return;
    const handle = searchRequest.begin();
    setSearching(true);
    setError(null);
    try {
      const results = await searchReleases(trimmed);
      if (!handle.isCurrent()) return;
      setSearchResults(results);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      const message =
        caught instanceof ApiError ? caught.message : 'Prowlarr release search failed.';
      setError(message);
      toast.error(message);
    } finally {
      if (handle.isCurrent()) {
        setSearching(false);
      }
    }
  }

  async function handleGrabRelease(release: ArrReleaseSearchResult) {
    addBusyId(release.id);
    try {
      const created = await createRequest({
        externalId: extractWorkCode(release.title) ?? release.id,
        title: release.title,
        requestedBy: username ?? 'admin',
        sourceUrl: release.downloadUrl,
        releaseOverride: {
          guid: release.id,
          indexerId: release.indexerId,
        },
      });
      setRequests((current) => [created, ...current]);
      toast.success(`Queued "${release.title}" from ${release.indexer}.`);
      await loadData({ silent: true });
    } catch (caught) {
      toast.error(caught instanceof ApiError ? caught.message : 'Failed to queue release.');
    } finally {
      removeBusyId(release.id);
    }
  }

  function handleSelectTab(tab: QueueTab) {
    setStatusFilter('all');
    updateParams({ tab }, { replace: true });
  }

  function toggleSort(column: ReleaseSortColumn) {
    if (sortColumn === column) {
      setSortDirection((current) => (current === 'asc' ? 'desc' : 'asc'));
    } else {
      setSortColumn(column);
      setSortDirection(column === 'sizeBytes' || column === 'seeders' ? 'desc' : 'asc');
    }
  }

  const normalizedFilter = debouncedFilterQuery.trim().toLowerCase();

  const availableStatuses = useMemo(() => {
    const source =
      activeTab === 'active'
        ? [...activeJobs.map((job) => job.status), ...activeRequests.map((req) => req.status)]
        : [...jobs.map((job) => job.status), ...requests.map((req) => req.status)];
    return Array.from(new Set(source.map((status) => status.trim().toLowerCase()))).sort();
  }, [activeJobs, activeRequests, activeTab, jobs, requests]);

  const filteredActiveJobs = useMemo(
    () =>
      activeJobs.filter((job) => {
        if (statusFilter !== 'all' && job.status.trim().toLowerCase() !== statusFilter) {
          return false;
        }
        if (!normalizedFilter) return true;
        return `${job.title} ${job.kind} ${job.message ?? ''}`
          .toLowerCase()
          .includes(normalizedFilter);
      }),
    [activeJobs, normalizedFilter, statusFilter],
  );

  const filteredActiveRequests = useMemo(
    () =>
      activeRequests.filter((request) => {
        if (statusFilter !== 'all' && request.status.trim().toLowerCase() !== statusFilter) {
          return false;
        }
        if (!normalizedFilter) return true;
        return `${request.title} ${request.workCode ?? ''} ${request.source ?? ''}`
          .toLowerCase()
          .includes(normalizedFilter);
      }),
    [activeRequests, normalizedFilter, statusFilter],
  );

  const filteredHistoryJobs = useMemo(
    () =>
      jobs.filter((job) => {
        if (statusFilter !== 'all' && job.status.trim().toLowerCase() !== statusFilter) {
          return false;
        }
        if (!normalizedFilter) return true;
        return `${job.title} ${job.kind} ${job.message ?? ''}`
          .toLowerCase()
          .includes(normalizedFilter);
      }),
    [jobs, normalizedFilter, statusFilter],
  );

  const filteredHistoryRequests = useMemo(
    () =>
      requests.filter((request) => {
        if (statusFilter !== 'all' && request.status.trim().toLowerCase() !== statusFilter) {
          return false;
        }
        if (!normalizedFilter) return true;
        return `${request.title} ${request.workCode ?? ''} ${request.source ?? ''}`
          .toLowerCase()
          .includes(normalizedFilter);
      }),
    [normalizedFilter, requests, statusFilter],
  );

  const visibleReleases = useMemo(() => {
    if (!searchResults) return null;
    const normalized = debouncedReleaseFilter.trim().toLowerCase();
    const filtered = searchResults.filter((release) => {
      if (protocolFilter !== 'all' && release.protocol.toLowerCase() !== protocolFilter) {
        return false;
      }
      if (!normalized) return true;
      return `${release.title} ${release.indexer} ${release.protocol}`
        .toLowerCase()
        .includes(normalized);
    });
    const multiplier = sortDirection === 'asc' ? 1 : -1;
    return [...filtered].sort((left, right) => {
      switch (sortColumn) {
        case 'sizeBytes':
          return (left.sizeBytes - right.sizeBytes) * multiplier;
        case 'seeders':
          return ((left.seeders ?? -1) - (right.seeders ?? -1)) * multiplier;
        case 'indexer':
          return left.indexer.localeCompare(right.indexer) * multiplier;
        case 'protocol':
          return left.protocol.localeCompare(right.protocol) * multiplier;
        case 'title':
        default:
          return left.title.localeCompare(right.title) * multiplier;
      }
    });
  }, [debouncedReleaseFilter, protocolFilter, searchResults, sortColumn, sortDirection]);

  const availableProtocols = useMemo(() => {
    if (!searchResults) return [];
    return Array.from(new Set(searchResults.map((item) => item.protocol.toLowerCase()))).sort();
  }, [searchResults]);

  const hasSeeders = Boolean(searchResults?.some((item) => typeof item.seeders === 'number'));
  const activeCount = activeJobs.length + activeRequests.length;

  function renderSortIcon(column: ReleaseSortColumn) {
    if (sortColumn !== column) return <ArrowUpDown className="h-3.5 w-3.5 text-slate-600" />;
    return sortDirection === 'asc' ? (
      <ArrowUp className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    ) : (
      <ArrowDown className="h-3.5 w-3.5 text-[var(--arr-accent-text)]" />
    );
  }

  return (
    <div className="space-y-5">
      <div className="flex items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Queue</h1>
        <button
          type="button"
          onClick={() => void loadData()}
          disabled={loading}
          className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-xs font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
        >
          <RefreshCw className={`h-3.5 w-3.5 ${loading ? 'animate-spin' : ''}`} />
          Refresh
        </button>
      </div>

      {error ? <ErrorBanner message={error} /> : null}

      <div
        role="tablist"
        aria-label="Queue sections"
        className="flex flex-wrap items-center gap-1 border-b border-[#1F2638]"
      >
        {(
          [
            { id: 'active', label: 'Active Queue', count: activeCount },
            { id: 'history', label: 'History & Requests', count: jobs.length + requests.length },
            { id: 'search', label: 'Prowlarr Search' },
          ] as const
        ).map((tab) => {
          const selected = activeTab === tab.id;
          return (
            <button
              key={tab.id}
              type="button"
              role="tab"
              aria-selected={selected}
              onClick={() => handleSelectTab(tab.id)}
              className={`-mb-px inline-flex items-center gap-2 border-b-2 px-4 py-2.5 text-sm font-medium transition ${
                selected
                  ? 'border-[var(--arr-accent-500)] text-[var(--arr-accent-text)]'
                  : 'border-transparent text-slate-400 hover:text-slate-200'
              }`}
            >
              <span>{tab.label}</span>
              {'count' in tab && tab.count > 0 ? (
                <span className="rounded-full bg-[#192033] px-1.5 py-0.5 text-[11px] leading-none text-slate-300 tabular-nums">
                  {tab.count}
                </span>
              ) : null}
            </button>
          );
        })}
      </div>

      {activeTab !== 'search' ? (
        <div className="space-y-5">
          <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
            <div className="relative flex-1 sm:max-w-sm">
              <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
              <input
                type="search"
                aria-label="Filter queue and requests"
                value={filterQuery}
                onChange={(event) => setFilterQuery(event.target.value)}
                placeholder="Filter by title or status…"
                className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
              />
            </div>

            <select
              aria-label="Filter by status"
              value={statusFilter}
              onChange={(event) => setStatusFilter(event.target.value)}
              className="rounded-lg border border-[#263049] bg-[#0B0D14] px-3 py-2 text-sm text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
            >
              <option value="all">All statuses</option>
              {availableStatuses.map((status) => (
                <option key={status} value={status}>
                  {status}
                </option>
              ))}
            </select>
          </div>

          <div className="grid grid-cols-1 gap-5 lg:grid-cols-2">
            <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-4">
              <div className="mb-3 flex items-center justify-between">
                <h2 className="flex items-center gap-2 text-sm font-semibold text-white">
                  <Activity className="h-4 w-4 text-[var(--arr-accent-text)]" />
                  Jobs
                </h2>
                <Badge tone="neutral">
                  {activeTab === 'active' ? filteredActiveJobs.length : filteredHistoryJobs.length}
                </Badge>
              </div>
              {(activeTab === 'active' ? filteredActiveJobs : filteredHistoryJobs).length === 0 ? (
                <p className="py-6 text-center text-xs text-slate-500">
                  {activeTab === 'active' ? 'No active jobs.' : 'No matching jobs.'}
                </p>
              ) : (
                <ul className="space-y-2.5">
                  {(activeTab === 'active' ? filteredActiveJobs : filteredHistoryJobs).map(
                    (job) => (
                      <li
                        key={job.id}
                        className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3"
                      >
                        <div className="flex items-start justify-between gap-3">
                          <div className="min-w-0">
                            <p className="truncate text-sm font-medium text-white">{job.title}</p>
                            <p className="mt-0.5 text-xs text-slate-400">{job.kind}</p>
                          </div>
                          <Badge tone={jobTone(job.status)}>{job.status}</Badge>
                        </div>
                        {typeof job.progress === 'number'
                          ? (() => {
                              const progressValue = Math.min(100, Math.max(0, job.progress));
                              return (
                                <div
                                  role="progressbar"
                                  aria-label={`${job.title} progress`}
                                  aria-valuenow={progressValue}
                                  aria-valuemin={0}
                                  aria-valuemax={100}
                                  className="mt-2 h-1.5 overflow-hidden rounded-full bg-[#1C2336]"
                                >
                                  <div
                                    className="h-full rounded-full bg-[var(--arr-accent-500)] transition-all"
                                    style={{ width: `${progressValue}%` }}
                                  />
                                </div>
                              );
                            })()
                          : null}
                        {job.message ? (
                          <p className="mt-1.5 text-xs text-slate-400">{job.message}</p>
                        ) : null}
                      </li>
                    ),
                  )}
                </ul>
              )}
            </section>

            <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-4">
              <div className="mb-3 flex items-center justify-between">
                <h2 className="text-sm font-semibold text-white">Requests</h2>
                <Badge>
                  {activeTab === 'active'
                    ? filteredActiveRequests.length
                    : filteredHistoryRequests.length}
                </Badge>
              </div>
              {(activeTab === 'active' ? filteredActiveRequests : filteredHistoryRequests)
                .length === 0 ? (
                <p className="py-6 text-center text-xs text-slate-500">
                  {activeTab === 'active' ? 'No active requests.' : 'No matching requests.'}
                </p>
              ) : (
                <ul className="space-y-2.5">
                  {(activeTab === 'active' ? filteredActiveRequests : filteredHistoryRequests).map(
                    (request) => {
                      const terminal = isTerminalStatus(request.status);
                      return (
                        <li
                          key={request.id}
                          className="flex items-start justify-between gap-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3"
                        >
                          <div className="min-w-0">
                            <p className="truncate text-sm font-medium text-white">
                              {request.title}
                            </p>
                            <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-slate-400">
                              {request.workCode ? <span>{request.workCode}</span> : null}
                              {request.source ? <span>· {request.source}</span> : null}
                              <Badge tone={jobTone(request.status)}>{request.status}</Badge>
                            </div>
                            {request.error ? (
                              <p className="mt-1 text-xs text-rose-300">{request.error}</p>
                            ) : null}
                          </div>
                          {!terminal ? (
                            <button
                              type="button"
                              disabled={isBusy(request.id)}
                              onClick={() => void handleCancelRequest(request)}
                              aria-label={`Cancel request ${request.title}`}
                              className="inline-flex shrink-0 items-center gap-1 rounded-lg border border-rose-500/35 bg-rose-500/10 px-2.5 py-1.5 text-xs font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
                            >
                              <Trash2 className="h-3.5 w-3.5" />
                              Cancel
                            </button>
                          ) : null}
                        </li>
                      );
                    },
                  )}
                </ul>
              )}
            </section>
          </div>
        </div>
      ) : (
        <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-4">
          <form onSubmit={handleSearch} className="flex flex-col gap-2 sm:flex-row">
            <div className="relative flex-1">
              <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
              <input
                type="search"
                aria-label="Search releases"
                value={searchQuery}
                onChange={(event) => setSearchQuery(event.target.value)}
                placeholder={searchPlaceholder}
                className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
              />
            </div>
            <button
              type="submit"
              disabled={searching || !searchQuery.trim()}
              className="inline-flex items-center justify-center gap-2 rounded-lg bg-[var(--arr-accent-btn-bg)] px-4 py-2 text-sm font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
            >
              <Search className="h-4 w-4" />
              {searching ? 'Searching…' : 'Search Releases'}
            </button>
          </form>

          {searchResults ? (
            <div className="mt-4 space-y-3">
              {searchResults.length > 0 ? (
                <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
                  <div className="relative flex-1 sm:max-w-xs">
                    <Search className="pointer-events-none absolute top-1/2 left-2.5 h-3.5 w-3.5 -translate-y-1/2 text-slate-500" />
                    <input
                      type="search"
                      aria-label="Filter results"
                      value={releaseFilter}
                      onChange={(event) => setReleaseFilter(event.target.value)}
                      placeholder="Filter results…"
                      className="w-full rounded-lg border border-[#232B40] bg-[#0B0D14] py-1.5 pr-3 pl-8 text-xs text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
                    />
                  </div>
                  <select
                    aria-label="Filter protocol"
                    value={protocolFilter}
                    onChange={(event) => setProtocolFilter(event.target.value)}
                    className="rounded-lg border border-[#232B40] bg-[#0B0D14] px-2.5 py-1.5 text-xs text-white focus:border-[var(--arr-accent-border)] focus:outline-none"
                  >
                    <option value="all">All protocols</option>
                    {availableProtocols.map((protocol) => (
                      <option key={protocol} value={protocol}>
                        {protocol.toUpperCase()}
                      </option>
                    ))}
                  </select>
                </div>
              ) : null}

              {visibleReleases && visibleReleases.length === 0 ? (
                <p className="py-6 text-center text-xs text-slate-500">
                  No releases matched your query.
                </p>
              ) : visibleReleases ? (
                <div className="overflow-x-auto">
                  <table className="w-full text-left text-sm">
                    <thead className="border-b border-[#1F2638] text-[11px] uppercase tracking-wide text-slate-500">
                      <tr>
                        <th
                          className="py-2 pr-4 font-medium"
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
                            Release
                            {renderSortIcon('title')}
                          </button>
                        </th>
                        <th
                          className="py-2 pr-4 font-medium"
                          aria-sort={
                            sortColumn === 'indexer'
                              ? sortDirection === 'asc'
                                ? 'ascending'
                                : 'descending'
                              : 'none'
                          }
                        >
                          <button
                            type="button"
                            onClick={() => toggleSort('indexer')}
                            className="inline-flex items-center gap-1 hover:text-slate-200"
                          >
                            Indexer
                            {renderSortIcon('indexer')}
                          </button>
                        </th>
                        <th
                          className="py-2 pr-4 font-medium"
                          aria-sort={
                            sortColumn === 'sizeBytes'
                              ? sortDirection === 'asc'
                                ? 'ascending'
                                : 'descending'
                              : 'none'
                          }
                        >
                          <button
                            type="button"
                            onClick={() => toggleSort('sizeBytes')}
                            className="inline-flex items-center gap-1 hover:text-slate-200"
                          >
                            Size
                            {renderSortIcon('sizeBytes')}
                          </button>
                        </th>
                        {hasSeeders ? (
                          <th
                            className="py-2 pr-4 font-medium"
                            aria-sort={
                              sortColumn === 'seeders'
                                ? sortDirection === 'asc'
                                  ? 'ascending'
                                  : 'descending'
                                : 'none'
                            }
                          >
                            <button
                              type="button"
                              onClick={() => toggleSort('seeders')}
                              className="inline-flex items-center gap-1 hover:text-slate-200"
                            >
                              Seeders
                              {renderSortIcon('seeders')}
                            </button>
                          </th>
                        ) : null}
                        <th
                          className="py-2 pr-4 font-medium"
                          aria-sort={
                            sortColumn === 'protocol'
                              ? sortDirection === 'asc'
                                ? 'ascending'
                                : 'descending'
                              : 'none'
                          }
                        >
                          <button
                            type="button"
                            onClick={() => toggleSort('protocol')}
                            className="inline-flex items-center gap-1 hover:text-slate-200"
                          >
                            Protocol
                            {renderSortIcon('protocol')}
                          </button>
                        </th>
                        <th className="py-2 text-right font-medium">Action</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-[#1A2030]">
                      {visibleReleases.map((release) => (
                        <tr
                          key={`${release.indexerId}:${release.id}`}
                          className="hover:bg-[#151B2A]"
                        >
                          <td className="py-2.5 pr-4 font-medium text-slate-100">
                            {release.title}
                          </td>
                          <td className="py-2.5 pr-4 text-xs text-slate-400">
                            {release.indexer}
                          </td>
                          <td className="py-2.5 pr-4 text-xs text-slate-300 tabular-nums">
                            {formatBytes(release.sizeBytes)}
                          </td>
                          {hasSeeders ? (
                            <td className="py-2.5 pr-4 text-xs text-slate-300 tabular-nums">
                              {release.seeders ?? '—'}
                            </td>
                          ) : null}
                          <td className="py-2.5 pr-4">
                            <Badge>{release.protocol.toUpperCase()}</Badge>
                          </td>
                          <td className="py-2.5 text-right">
                            <button
                              type="button"
                              disabled={isBusy(release.id)}
                              onClick={() => void handleGrabRelease(release)}
                              className="inline-flex items-center gap-1 rounded-lg bg-[var(--arr-accent-btn-bg)] px-2.5 py-1 text-xs font-semibold text-[var(--arr-accent-btn-fg)] transition hover:bg-[var(--arr-accent-btn-hover)] disabled:opacity-50"
                            >
                              <Download className="h-3.5 w-3.5" />
                              {grabLabel}
                            </button>
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              ) : null}
            </div>
          ) : (
            <p className="py-8 text-center text-xs text-slate-500">
              Enter a query to search configured Prowlarr indexers.
            </p>
          )}
        </section>
      )}
    </div>
  );
}
