import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { ConfirmDialog, useDebouncedValue, useToast } from '@uniseerr/arr-ui/primitives';
import { AlertCircle, RefreshCw, Search, X } from 'lucide-react';
import { useEffect, useMemo, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import {
  deleteIssue,
  ISSUE_TYPES,
  listIssues,
  updateIssueStatus,
  type IssueStatus,
  type IssueType,
  type MediaIssue,
} from '../../core/api/issues';
import { queryKeys } from '../../core/api/queryKeys';
import { DEFAULT_LIST_PAGE_LIMIT } from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { PaginationBar } from '../../core/ui/PaginationBar';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { IssueRow } from './IssueRow';
import { IssueThreadModal } from './IssueThreadModal';

type IssueStatusTab = 'open' | 'resolved' | 'all';
type IssueTypeFilter = 'all' | IssueType;

const STATUS_TABS: readonly { id: IssueStatusTab; label: string }[] = [
  { id: 'open', label: 'Open' },
  { id: 'resolved', label: 'Resolved' },
  { id: 'all', label: 'All' },
];

function parsePositivePage(raw: string | null): number {
  const parsed = raw ? Number.parseInt(raw, 10) : 1;
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 1;
}

function parseStatusTab(raw: string | null): IssueStatusTab {
  if (raw === 'open' || raw === 'resolved') {
    return raw;
  }
  return 'all';
}

function parseTypeFilter(raw: string | null): IssueTypeFilter {
  if (raw === 'video' || raw === 'audio' || raw === 'subtitles' || raw === 'other') {
    return raw;
  }
  return 'all';
}

export function IssuesPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [searchParams, setSearchParams] = useSearchParams();

  const statusTab = parseStatusTab(searchParams.get('status'));
  const typeFilter = parseTypeFilter(searchParams.get('type'));
  const page = parsePositivePage(searchParams.get('page'));
  const limit = DEFAULT_LIST_PAGE_LIMIT;
  const offset = (page - 1) * limit;
  const urlQuery = searchParams.get('q') ?? '';
  const activeIssueId = searchParams.get('issue')?.trim() || null;

  const [searchInput, setSearchInput] = useState(urlQuery);
  const debouncedSearch = useDebouncedValue(searchInput, 150);
  const effectiveSearch = searchInput.length === 0 ? '' : debouncedSearch;
  const serverQuery = effectiveSearch.trim() || undefined;
  const effectiveOffset = (serverQuery ?? '') !== urlQuery.trim() ? 0 : offset;
  const [pendingDelete, setPendingDelete] = useState<MediaIssue | null>(null);

  useEffect(() => {
    setSearchInput(urlQuery);
  }, [urlQuery]);

  useEffect(() => {
    if (debouncedSearch !== searchInput) {
      return;
    }
    const trimmed = debouncedSearch.trim();
    if (trimmed === urlQuery.trim()) {
      return;
    }
    const next = new URLSearchParams(searchParams);
    next.delete('page');
    if (trimmed) {
      next.set('q', trimmed);
    } else {
      next.delete('q');
    }
    setSearchParams(next, { replace: true });
  }, [debouncedSearch, searchInput, searchParams, setSearchParams, urlQuery]);

  const serverFilters = useMemo(
    () => ({
      ...(statusTab !== 'all' ? { status: statusTab as IssueStatus } : {}),
      ...(typeFilter !== 'all' ? { issueType: typeFilter as IssueType } : {}),
      ...(serverQuery ? { query: serverQuery } : {}),
      limit,
      offset: effectiveOffset,
    }),
    [statusTab, typeFilter, serverQuery, limit, effectiveOffset],
  );

  const issuesQuery = useQuery({
    queryKey: queryKeys.issues(serverFilters),
    queryFn: ({ signal }) => listIssues(serverFilters, signal),
  });

  function updateParams(mutator: (params: URLSearchParams) => void, replace = true) {
    const next = new URLSearchParams(searchParams);
    mutator(next);
    setSearchParams(next, { replace });
  }

  const statusMutation = useMutation({
    mutationFn: ({ id, status }: { id: string; status: IssueStatus }) =>
      updateIssueStatus(id, status),
    onSuccess: async (_updated, variables) => {
      pushToast(
        variables.status === 'resolved' ? 'Issue marked resolved' : 'Issue reopened',
        'success',
      );
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: queryKeys.issuesAll }),
        queryClient.invalidateQueries({ queryKey: queryKeys.issue(variables.id) }),
      ]);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to update issue status.',
        'error',
      );
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) => deleteIssue(id),
    onSuccess: async (_void, deletedId) => {
      setPendingDelete(null);
      if (activeIssueId === deletedId) {
        updateParams((params) => params.delete('issue'));
      }
      queryClient.removeQueries({ queryKey: queryKeys.issue(deletedId), exact: true });
      pushToast('Issue deleted', 'success');
      await queryClient.invalidateQueries({ queryKey: queryKeys.issuesAll });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to delete issue.', 'error');
    },
  });

  const issues = useMemo(
    () => (Array.isArray(issuesQuery.data?.items) ? issuesQuery.data.items : []),
    [issuesQuery.data],
  );
  const total = issuesQuery.data?.total ?? issues.length;
  const hasMore = Boolean(issuesQuery.data?.hasMore);

  const isFiltered = statusTab !== 'all' || typeFilter !== 'all' || Boolean(serverQuery);

  const tabCounts = useMemo(() => {
    if (isFiltered || hasMore || page > 1) {
      return null;
    }
    let open = 0;
    let resolved = 0;
    for (const issue of issues) {
      if (issue.status === 'open') open += 1;
      else if (issue.status === 'resolved') resolved += 1;
    }
    return { open, resolved, all: issues.length };
  }, [isFiltered, hasMore, page, issues]);

  const selectedSummary = useMemo(
    () => issues.find((entry) => entry.id === activeIssueId) ?? null,
    [issues, activeIssueId],
  );

  const busy = statusMutation.isPending || deleteMutation.isPending;

  function clearFilters() {
    setSearchInput('');
    setSearchParams(new URLSearchParams(), { replace: true });
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <h1 className="text-2xl font-bold tracking-tight text-white">Issues</h1>

        <button
          type="button"
          onClick={() => void issuesQuery.refetch()}
          className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800"
        >
          <RefreshCw
            className={`h-4 w-4 ${issuesQuery.isFetching ? 'animate-spin' : ''}`}
            aria-hidden="true"
          />
          Refresh
        </button>
      </div>

      <div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
        <div
          className="scrollbar-thin flex gap-1.5 overflow-x-auto pb-1"
          role="tablist"
          aria-label="Issue status"
        >
          {STATUS_TABS.map((tab) => {
            const active = statusTab === tab.id;
            const count = tabCounts ? tabCounts[tab.id] : active ? total : null;
            return (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={active}
                onClick={() =>
                  updateParams((params) => {
                    params.delete('page');
                    if (tab.id === 'all') {
                      params.delete('status');
                    } else {
                      params.set('status', tab.id);
                    }
                  })
                }
                className={`inline-flex shrink-0 items-center gap-1.5 rounded-full px-3.5 py-1.5 text-xs font-semibold transition ${
                  active
                    ? 'bg-sky-600 text-white'
                    : 'border border-slate-700/70 bg-[#141c2f] text-slate-300 hover:text-white'
                }`}
              >
                {tab.label}
                {count !== null ? (
                  <span
                    className={`rounded-full px-1.5 py-0.2 text-[10px] ${
                      active ? 'bg-white/20 text-white' : 'bg-slate-800 text-slate-400'
                    }`}
                  >
                    {count}
                  </span>
                ) : null}
              </button>
            );
          })}
        </div>

        <div className="relative w-full lg:w-72">
          <Search
            className="pointer-events-none absolute top-1/2 left-3 h-4 w-4 -translate-y-1/2 text-slate-500"
            aria-hidden="true"
          />
          <input
            type="search"
            value={searchInput}
            onChange={(event) => setSearchInput(event.target.value)}
            placeholder="Filter issues…"
            aria-label="Filter issues"
            className="w-full rounded-xl border border-slate-700 bg-[#141c2f] py-2 pr-8 pl-9 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          {searchInput ? (
            <button
              type="button"
              onClick={() => {
                setSearchInput('');
                updateParams((params) => {
                  params.delete('q');
                  params.delete('page');
                });
              }}
              aria-label="Clear issue search"
              className="absolute top-1/2 right-2 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
            >
              <X className="h-3.5 w-3.5" aria-hidden="true" />
            </button>
          ) : null}
        </div>
      </div>

      <div
        className="scrollbar-thin flex flex-wrap items-center gap-1.5"
        aria-label="Issue type filter"
      >
        <button
          type="button"
          onClick={() =>
            updateParams((params) => {
              params.delete('page');
              params.delete('type');
            })
          }
          className={`rounded-lg px-3 py-1.5 text-xs font-medium transition ${
            typeFilter === 'all'
              ? 'bg-slate-700 text-white'
              : 'border border-slate-800 bg-[#141c2f] text-slate-400 hover:text-slate-100'
          }`}
        >
          All types
        </button>
        {ISSUE_TYPES.map((entry) => {
          const active = typeFilter === entry.value;
          return (
            <button
              key={entry.value}
              type="button"
              onClick={() =>
                updateParams((params) => {
                  params.delete('page');
                  params.set('type', entry.value);
                })
              }
              className={`rounded-lg px-3 py-1.5 text-xs font-medium transition ${
                active
                  ? 'bg-slate-700 text-white'
                  : 'border border-slate-800 bg-[#141c2f] text-slate-400 hover:text-slate-100'
              }`}
            >
              {entry.label}
            </button>
          );
        })}
      </div>

      {issuesQuery.isLoading ? (
        <LoadingState label="Loading issues…" className="py-16" />
      ) : issuesQuery.isError ? (
        <QueryErrorBanner
          error={issuesQuery.error}
          fallbackMessage="Unable to load issues."
          onRetry={() => void issuesQuery.refetch()}
        />
      ) : issues.length === 0 && effectiveOffset === 0 && !isFiltered ? (
        <EmptyState
          icon={AlertCircle}
          title="No issues reported"
          description="Playback, subtitle, and metadata issues reported by users will appear here."
        />
      ) : (
        <div className="space-y-4">
          {issues.length === 0 ? (
            <EmptyState
              icon={AlertCircle}
              title={effectiveOffset > 0 ? 'No issues on this page' : 'No matching issues'}
              description={
                effectiveOffset > 0
                  ? 'Use Previous to return to an earlier page.'
                  : 'Try another status tab, issue type filter, or search term.'
              }
              action={
                effectiveOffset === 0 ? (
                  <button
                    type="button"
                    onClick={clearFilters}
                    className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
                  >
                    Clear filters
                  </button>
                ) : undefined
              }
            />
          ) : (
            <div className="space-y-3">
              {issues.map((issue) => (
                <IssueRow
                  key={issue.id}
                  issue={issue}
                  isAdmin={isAdmin}
                  effectiveAllowAdult={auth.effectiveAllowAdult}
                  busy={busy}
                  onOpenComments={() =>
                    updateParams((params) => params.set('issue', issue.id), false)
                  }
                  onSetStatus={(status) => statusMutation.mutate({ id: issue.id, status })}
                  onDelete={() => setPendingDelete(issue)}
                />
              ))}
            </div>
          )}

          <PaginationBar
            offset={effectiveOffset}
            limit={limit}
            total={total}
            itemCount={issues.length}
            hasMore={hasMore}
            isFetching={issuesQuery.isFetching}
            onPageChange={(nextPage) =>
              updateParams((params) => {
                if (nextPage <= 1) {
                  params.delete('page');
                } else {
                  params.set('page', String(nextPage));
                }
              })
            }
          />
        </div>
      )}

      {activeIssueId ? (
        <IssueThreadModal
          key={activeIssueId}
          issueId={activeIssueId}
          summary={selectedSummary}
          effectiveAllowAdult={auth.effectiveAllowAdult}
          statusBusy={statusMutation.isPending}
          onClose={() => updateParams((params) => params.delete('issue'))}
        />
      ) : null}

      <ConfirmDialog
        open={pendingDelete !== null}
        title="Delete issue?"
        description={
          pendingDelete ? (
            <>
              This will permanently remove the issue for{' '}
              <span className="font-semibold text-white">{pendingDelete.title}</span> and all of its
              comments.
            </>
          ) : null
        }
        confirmLabel="Delete"
        busy={deleteMutation.isPending}
        onCancel={() => setPendingDelete(null)}
        onConfirm={() => {
          if (pendingDelete) {
            deleteMutation.mutate(pendingDelete.id);
          }
        }}
      />
    </div>
  );
}
