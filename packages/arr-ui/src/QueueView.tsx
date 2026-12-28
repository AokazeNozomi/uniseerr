import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { Activity, Download, RefreshCw, Search, Trash2 } from 'lucide-react';
import { isAbortError, useBusyIds, useLatestRequest } from './async';
import { ApiError, formatBytes } from './http';
import { Badge, ErrorBanner, NoticeBanner, type BadgeTone } from './ui';

export interface ArrQueueJob {
  id: string;
  title: string;
  kind: string;
  status: string;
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
  downloadUrl?: string | null;
}

export interface ArrCreateRequestInput {
  externalId: string;
  title: string;
  requestedBy: string;
  sourceUrl?: string | null;
  releaseOverride: { guid: string; indexerId: number };
}

const WORK_CODE_PATTERN = /(?<![A-Za-z0-9])([RBV]J\d{6,8})(?![A-Za-z0-9])/i;
const NON_CANCELLABLE_STATUSES = new Set(['cancelled', 'completed', 'failed']);

function extractWorkCode(title: string): string | null {
  const match = WORK_CODE_PATTERN.exec(title);
  return match ? match[1].toUpperCase() : null;
}

function jobTone(status: string): BadgeTone {
  switch (status.toLowerCase()) {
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

export function ArrQueueView({
  username,
  subtitle,
  searchDescription,
  searchPlaceholder,
  grabLabel,
  getQueue,
  getRequests,
  cancelRequest,
  searchReleases,
  createRequest,
}: {
  username?: string | null;
  subtitle: string;
  searchDescription: string;
  searchPlaceholder: string;
  grabLabel: string;
  getQueue: () => Promise<ArrQueueJob[]>;
  getRequests: () => Promise<ArrMediaRequest[]>;
  cancelRequest: (requestId: string) => Promise<ArrMediaRequest>;
  searchReleases: (query: string) => Promise<ArrReleaseSearchResult[]>;
  createRequest: (input: ArrCreateRequestInput) => Promise<ArrMediaRequest>;
}) {
  const [jobs, setJobs] = useState<ArrQueueJob[]>([]);
  const [requests, setRequests] = useState<ArrMediaRequest[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const [searchQuery, setSearchQuery] = useState('');
  const [searching, setSearching] = useState(false);
  const [searchResults, setSearchResults] = useState<ArrReleaseSearchResult[] | null>(null);
  const { addBusyId, removeBusyId, isBusy } = useBusyIds();
  const dataRequest = useLatestRequest();
  const searchRequest = useLatestRequest();

  const loadData = useCallback(async () => {
    const handle = dataRequest.begin();
    setLoading(true);
    setError(null);
    try {
      const [queueItems, requestItems] = await Promise.all([getQueue(), getRequests()]);
      if (!handle.isCurrent()) return;
      setJobs(queueItems);
      setRequests(requestItems);
    } catch (caught) {
      if (!handle.isCurrent() || isAbortError(caught)) return;
      setError(caught instanceof ApiError ? caught.message : 'Failed to load queue and requests.');
    } finally {
      if (handle.isCurrent()) {
        setLoading(false);
      }
    }
  }, [dataRequest, getQueue, getRequests]);

  useEffect(() => {
    void loadData();
  }, [loadData]);

  async function handleCancelRequest(request: ArrMediaRequest) {
    addBusyId(request.id);
    setError(null);
    setNotice(null);
    try {
      const updated = await cancelRequest(request.id);
      setRequests((current) =>
        current.map((item) => (item.id === request.id ? updated : item)),
      );
      setNotice(`Cancelled request "${request.title}".`);
      await loadData();
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to cancel request.');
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
      setError(caught instanceof ApiError ? caught.message : 'Prowlarr release search failed.');
    } finally {
      if (handle.isCurrent()) {
        setSearching(false);
      }
    }
  }

  async function handleGrabRelease(release: ArrReleaseSearchResult) {
    addBusyId(release.id);
    setError(null);
    setNotice(null);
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
      setNotice(`Queued "${release.title}" from ${release.indexer}.`);
      await loadData();
    } catch (caught) {
      setError(caught instanceof ApiError ? caught.message : 'Failed to queue release.');
    } finally {
      removeBusyId(release.id);
    }
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h1 className="text-2xl font-semibold tracking-tight text-white">Queue & Requests</h1>
          <p className="mt-1 text-sm text-slate-400">{subtitle}</p>
        </div>
        <button
          type="button"
          onClick={() => void loadData()}
          disabled={loading}
          className="inline-flex items-center gap-2 rounded-lg border border-[#232B40] bg-[#111520] px-3 py-2 text-sm font-medium text-slate-200 transition hover:bg-[#192033] disabled:opacity-50"
        >
          <RefreshCw className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
          Refresh
        </button>
      </div>

      {error ? <ErrorBanner message={error} /> : null}
      {notice ? <NoticeBanner message={notice} /> : null}

      <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
        <h2 className="text-base font-semibold text-white">Interactive Prowlarr Search</h2>
        <p className="mt-0.5 text-xs text-slate-400">{searchDescription}</p>

        <form onSubmit={handleSearch} className="mt-4 flex flex-col gap-2 sm:flex-row">
          <div className="relative flex-1">
            <Search className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500" />
            <input
              type="search"
              aria-label="Search releases"
              value={searchQuery}
              onChange={(event) => setSearchQuery(event.target.value)}
              placeholder={searchPlaceholder}
              className="w-full rounded-lg border border-[#263049] bg-[#0B0D14] py-2 pr-3 pl-9 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none"
            />
          </div>
          <button
            type="submit"
            disabled={searching || !searchQuery.trim()}
            className="inline-flex items-center justify-center gap-2 rounded-lg bg-indigo-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-50"
          >
            <Search className="h-4 w-4" />
            {searching ? 'Searching…' : 'Search Releases'}
          </button>
        </form>

        {searchResults ? (
          <div className="mt-4 overflow-x-auto">
            {searchResults.length === 0 ? (
              <p className="py-4 text-center text-xs text-slate-500">No releases matched your query.</p>
            ) : (
              <table className="w-full text-left text-sm">
                <thead className="border-b border-[#1F2638] text-xs uppercase text-slate-500">
                  <tr>
                    <th className="py-2 pr-4 font-medium">Release</th>
                    <th className="py-2 pr-4 font-medium">Indexer</th>
                    <th className="py-2 pr-4 font-medium">Size</th>
                    <th className="py-2 pr-4 font-medium">Protocol</th>
                    <th className="py-2 text-right font-medium">Action</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-[#1A2030]">
                  {searchResults.map((release) => (
                    <tr key={`${release.indexerId}:${release.id}`} className="hover:bg-[#151B2A]">
                      <td className="py-3 pr-4 font-medium text-slate-100">{release.title}</td>
                      <td className="py-3 pr-4 text-xs text-slate-400">{release.indexer}</td>
                      <td className="py-3 pr-4 text-xs text-slate-300 tabular-nums">
                        {formatBytes(release.sizeBytes)}
                      </td>
                      <td className="py-3 pr-4">
                        <Badge>{release.protocol.toUpperCase()}</Badge>
                      </td>
                      <td className="py-3 text-right">
                        <button
                          type="button"
                          disabled={isBusy(release.id)}
                          onClick={() => void handleGrabRelease(release)}
                          className="inline-flex items-center gap-1 rounded-lg bg-indigo-600/90 px-2.5 py-1 text-xs font-medium text-white hover:bg-indigo-500 disabled:opacity-50"
                        >
                          <Download className="h-3.5 w-3.5" />
                          {grabLabel}
                        </button>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            )}
          </div>
        ) : null}
      </section>

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
        <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
          <div className="mb-4 flex items-center justify-between">
            <h2 className="flex items-center gap-2 text-base font-semibold text-white">
              <Activity className="h-4 w-4 text-indigo-400" />
              Jobs Queue
            </h2>
            <Badge tone="indigo">{jobs.length}</Badge>
          </div>
          {jobs.length === 0 ? (
            <p className="py-6 text-center text-xs text-slate-500">No active or recent jobs.</p>
          ) : (
            <ul className="space-y-3">
              {jobs.map((job) => (
                <li
                  key={job.id}
                  className="rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5"
                >
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0">
                      <p className="truncate text-sm font-medium text-white">{job.title}</p>
                      <p className="mt-0.5 text-xs text-slate-400">{job.kind}</p>
                    </div>
                    <Badge tone={jobTone(job.status)}>{job.status}</Badge>
                  </div>
                  {typeof job.progress === 'number' ? (
                    (() => {
                      const progressValue = Math.min(100, Math.max(0, job.progress));
                      return (
                        <div
                          role="progressbar"
                          aria-label={`${job.title} progress`}
                          aria-valuenow={progressValue}
                          aria-valuemin={0}
                          aria-valuemax={100}
                          className="mt-2.5 h-1.5 overflow-hidden rounded-full bg-[#1C2336]"
                        >
                          <div
                            className="h-full rounded-full bg-indigo-500 transition-all"
                            style={{ width: `${progressValue}%` }}
                          />
                        </div>
                      );
                    })()
                  ) : null}
                  {job.message ? <p className="mt-2 text-xs text-slate-400">{job.message}</p> : null}
                </li>
              ))}
            </ul>
          )}
        </section>

        <section className="rounded-xl border border-[#1F2638] bg-[#111520] p-5">
          <div className="mb-4 flex items-center justify-between">
            <h2 className="text-base font-semibold text-white">Requests</h2>
            <Badge>{requests.length}</Badge>
          </div>
          {requests.length === 0 ? (
            <p className="py-6 text-center text-xs text-slate-500">No pending or historical requests.</p>
          ) : (
            <ul className="space-y-3">
              {requests.map((request) => (
                <li
                  key={request.id}
                  className="flex items-start justify-between gap-3 rounded-lg border border-[#1F2638] bg-[#0B0D14] p-3.5"
                >
                  <div className="min-w-0">
                    <p className="truncate text-sm font-medium text-white">{request.title}</p>
                    <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-slate-400">
                      {request.workCode ? <span>{request.workCode}</span> : null}
                      {request.source ? <span>· {request.source}</span> : null}
                      <Badge tone={jobTone(request.status)}>{request.status}</Badge>
                    </div>
                    {request.error ? <p className="mt-1 text-xs text-rose-300">{request.error}</p> : null}
                  </div>
                  <button
                    type="button"
                    disabled={
                      isBusy(request.id) ||
                      NON_CANCELLABLE_STATUSES.has(request.status.toLowerCase())
                    }
                    onClick={() => void handleCancelRequest(request)}
                    aria-label={`Cancel request ${request.title}`}
                    className="inline-flex items-center gap-1 rounded-lg border border-rose-500/35 bg-rose-500/10 px-2.5 py-1.5 text-xs font-medium text-rose-200 transition hover:bg-rose-500/20 disabled:opacity-50"
                  >
                    <Trash2 className="h-3.5 w-3.5" />
                    Cancel
                  </button>
                </li>
              ))}
            </ul>
          )}
        </section>
      </div>
    </div>
  );
}
