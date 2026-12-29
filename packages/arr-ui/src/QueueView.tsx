import { useMutation, useQueryClient } from '@tanstack/react-query';
import { useMemo, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { Activity, RefreshCw, Search, Trash2 } from 'lucide-react';
import type { ArrBaseMediaRequest } from './api';
import { useBusyIds, useDebouncedValue } from './primitives/hooks';
import { ProwlarrReleaseSearchPanel } from './ProwlarrReleaseSearchPanel';
import {
  arrQueryKeys,
  formatActionError,
  isTerminalStatus,
  useArrApi,
  useArrQueue,
  useArrRequests,
} from './queries';
import { useToast } from './Toast';
import { Badge, ErrorBanner, type BadgeTone } from './ui';

export type QueueTab = 'active' | 'history' | 'search';

const SEARCH_DEBOUNCE_MS = 150;

function parseQueueTab(raw: string | null): QueueTab {
  if (raw === 'history' || raw === 'search' || raw === 'active') {
    return raw;
  }
  return 'active';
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
  searchPlaceholder: string;
  grabLabel: string;
}

export function ArrQueueView({ searchPlaceholder, grabLabel }: ArrQueueViewProps) {
  const api = useArrApi();
  const queryClient = useQueryClient();
  const toast = useToast();
  const [searchParams, setSearchParams] = useSearchParams();
  const activeTab = parseQueueTab(searchParams.get('tab'));

  const queueQuery = useArrQueue();
  const requestsQuery = useArrRequests();

  const [filterQuery, setFilterQuery] = useState('');
  const [statusFilter, setStatusFilter] = useState('all');
  const [searchError, setSearchError] = useState<string | null>(null);
  const debouncedFilterQuery = useDebouncedValue(filterQuery, SEARCH_DEBOUNCE_MS);
  const { addBusyId, removeBusyId, isBusy } = useBusyIds();

  const jobs = useMemo(() => queueQuery.data ?? [], [queueQuery.data]);
  const requests = useMemo(() => requestsQuery.data ?? [], [requestsQuery.data]);
  const loading = queueQuery.isFetching || requestsQuery.isFetching;
  const queryError = queueQuery.error ?? requestsQuery.error;
  const error =
    searchError ??
    (queryError ? formatActionError(queryError, 'Failed to load queue and requests.') : null);

  const cancelMutation = useMutation({
    mutationFn: async (request: ArrBaseMediaRequest) => {
      const updated = await api.cancelRequest(request.id);
      queryClient.setQueryData<ArrBaseMediaRequest[]>(arrQueryKeys.requests, (current) =>
        current ? current.map((item) => (item.id === request.id ? updated : item)) : [updated],
      );
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: arrQueryKeys.queue }),
        queryClient.invalidateQueries({ queryKey: arrQueryKeys.requests }),
      ]);
      return updated;
    },
  });

  async function handleCancelRequest(request: ArrBaseMediaRequest) {
    addBusyId(request.id);
    try {
      await cancelMutation.mutateAsync(request);
      toast.success(`Cancelled "${request.title}".`);
    } catch (caught) {
      toast.error(formatActionError(caught, 'Failed to cancel request.'));
    } finally {
      removeBusyId(request.id);
    }
  }

  function handleSelectTab(tab: QueueTab) {
    setStatusFilter('all');
    setSearchError(null);
    setSearchParams(
      (current) => {
        const next = new URLSearchParams(current);
        next.set('tab', tab);
        return next;
      },
      { replace: true },
    );
  }

  function handleRefresh() {
    setSearchError(null);
    void Promise.all([queueQuery.refetch(), requestsQuery.refetch()]);
  }

  const activeJobs = useMemo(
    () => jobs.filter((job) => !isTerminalStatus(job.status)),
    [jobs],
  );
  const activeRequests = useMemo(
    () => requests.filter((request) => !isTerminalStatus(request.status)),
    [requests],
  );

  const normalizedFilter = debouncedFilterQuery.trim().toLowerCase();

  const availableStatuses = useMemo(() => {
    const source =
      activeTab === 'active'
        ? [...activeJobs.map((job) => job.status), ...activeRequests.map((req) => req.status)]
        : [...jobs.map((job) => job.status), ...requests.map((req) => req.status)];
    return Array.from(new Set(source.map((status) => status.trim().toLowerCase()))).sort();
  }, [activeJobs, activeRequests, activeTab, jobs, requests]);

  const displayedJobs = useMemo(() => {
    const source = activeTab === 'active' ? activeJobs : jobs;
    return source.filter((job) => {
      if (statusFilter !== 'all' && job.status.trim().toLowerCase() !== statusFilter) {
        return false;
      }
      if (!normalizedFilter) return true;
      return `${job.title} ${job.kind} ${job.message ?? ''}`
        .toLowerCase()
        .includes(normalizedFilter);
    });
  }, [activeJobs, activeTab, jobs, normalizedFilter, statusFilter]);

  const displayedRequests = useMemo(() => {
    const source = activeTab === 'active' ? activeRequests : requests;
    return source.filter((request) => {
      if (statusFilter !== 'all' && request.status.trim().toLowerCase() !== statusFilter) {
        return false;
      }
      if (!normalizedFilter) return true;
      return `${request.title} ${request.workCode ?? ''} ${request.source ?? ''}`
        .toLowerCase()
        .includes(normalizedFilter);
    });
  }, [activeRequests, activeTab, normalizedFilter, requests, statusFilter]);

  const activeCount = activeJobs.length + activeRequests.length;

  return (
    <div className="space-y-5">
      <div className="flex items-center justify-between gap-3">
        <h1 className="text-2xl font-semibold tracking-tight text-white">Queue</h1>
        <button
          type="button"
          onClick={handleRefresh}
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
                <Badge tone="neutral">{displayedJobs.length}</Badge>
              </div>
              {displayedJobs.length === 0 ? (
                <p className="py-6 text-center text-xs text-slate-500">
                  {activeTab === 'active' ? 'No active jobs.' : 'No matching jobs.'}
                </p>
              ) : (
                <ul className="space-y-2.5">
                  {displayedJobs.map((job) => (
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
                  ))}
                </ul>
              )}
            </section>

            <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-4">
              <div className="mb-3 flex items-center justify-between">
                <h2 className="text-sm font-semibold text-white">Requests</h2>
                <Badge>{displayedRequests.length}</Badge>
              </div>
              {displayedRequests.length === 0 ? (
                <p className="py-6 text-center text-xs text-slate-500">
                  {activeTab === 'active' ? 'No active requests.' : 'No matching requests.'}
                </p>
              ) : (
                <ul className="space-y-2.5">
                  {displayedRequests.map((request) => {
                    const terminal = isTerminalStatus(request.status);
                    return (
                      <li
                        key={request.id}
                        className="flex items-start justify-between gap-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3"
                      >
                        <div className="min-w-0">
                          <p className="truncate text-sm font-medium text-white">{request.title}</p>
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
                  })}
                </ul>
              )}
            </section>
          </div>
        </div>
      ) : (
        <ProwlarrReleaseSearchPanel
          searchPlaceholder={searchPlaceholder}
          grabLabel={grabLabel}
          onError={setSearchError}
        />
      )}
    </div>
  );
}
