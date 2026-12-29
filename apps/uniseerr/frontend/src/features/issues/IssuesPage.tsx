import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  AlertCircle,
  CheckCircle2,
  MessageSquare,
  RefreshCw,
  RotateCcw,
  Search,
  Send,
  Trash2,
  X,
} from 'lucide-react';
import { useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import {
  addIssueComment,
  deleteIssue,
  getIssue,
  ISSUE_TYPES,
  issueTypeLabel,
  listIssues,
  updateIssueStatus,
  type IssueStatus,
  type IssueType,
  type MediaIssue,
} from '../../core/api/issues';
import { mediaDomainLabel } from '../../core/api/types';
import { useDebouncedValue } from '../../core/hooks/useDebouncedValue';
import { Badge } from '../../core/ui/Badge';
import { ConfirmDialog } from '../../core/ui/ConfirmDialog';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';

type IssueStatusTab = 'open' | 'resolved' | 'all';
type IssueTypeFilter = 'all' | IssueType;

const STATUS_TABS: readonly { id: IssueStatusTab; label: string }[] = [
  { id: 'open', label: 'Open' },
  { id: 'resolved', label: 'Resolved' },
  { id: 'all', label: 'All' },
];

const MAX_COMMENT_LENGTH = 2000;

function formatTimestamp(raw?: string): string | null {
  if (!raw) {
    return null;
  }
  const date = new Date(raw);
  if (Number.isNaN(date.getTime())) {
    return null;
  }
  return date.toLocaleString(undefined, {
    dateStyle: 'medium',
    timeStyle: 'short',
  });
}

function formatEpisodeScope(issue: Pick<MediaIssue, 'problemSeason' | 'problemEpisode'>): string | null {
  const hasSeason = typeof issue.problemSeason === 'number' && issue.problemSeason > 0;
  const hasEpisode = typeof issue.problemEpisode === 'number' && issue.problemEpisode > 0;
  if (hasSeason && hasEpisode) {
    return `S${issue.problemSeason} E${issue.problemEpisode}`;
  }
  if (hasSeason) {
    return `S${issue.problemSeason}`;
  }
  if (hasEpisode) {
    return `E${issue.problemEpisode}`;
  }
  return null;
}

function issueTypeTone(type: IssueType): 'sky' | 'amber' | 'neutral' {
  switch (type) {
    case 'video':
    case 'audio':
      return 'amber';
    case 'subtitles':
      return 'sky';
    case 'other':
      return 'neutral';
  }
}

export function IssuesPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [statusTab, setStatusTab] = useState<IssueStatusTab>('all');
  const [typeFilter, setTypeFilter] = useState<IssueTypeFilter>('all');
  const [searchInput, setSearchInput] = useState('');
  const debouncedSearch = useDebouncedValue(searchInput, 150);

  const [activeIssueId, setActiveIssueId] = useState<string | null>(null);
  const [replyText, setReplyText] = useState('');
  const [pendingDelete, setPendingDelete] = useState<MediaIssue | null>(null);

  const issuesQuery = useQuery({
    queryKey: ['issues'],
    queryFn: ({ signal }) => listIssues(undefined, signal),
  });

  const activeIssueQuery = useQuery({
    queryKey: ['issue', activeIssueId],
    enabled: activeIssueId !== null,
    queryFn: ({ signal }) => getIssue(activeIssueId!, signal),
  });

  const statusMutation = useMutation({
    mutationFn: ({ id, status }: { id: string; status: IssueStatus }) =>
      updateIssueStatus(id, status),
    onSuccess: async (_updated, variables) => {
      pushToast(
        variables.status === 'resolved' ? 'Issue marked resolved' : 'Issue reopened',
        'success',
      );
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['issues'] }),
        queryClient.invalidateQueries({ queryKey: ['issue', variables.id] }),
      ]);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to update issue status.',
        'error',
      );
    },
  });

  const commentMutation = useMutation({
    mutationFn: ({ id, message }: { id: string; message: string }) => addIssueComment(id, message),
    onSuccess: async (_comment, variables) => {
      setReplyText('');
      pushToast('Comment posted', 'success');
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['issue', variables.id] }),
        queryClient.invalidateQueries({ queryKey: ['issues'] }),
      ]);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to post comment.', 'error');
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) => deleteIssue(id),
    onSuccess: async (_void, deletedId) => {
      setPendingDelete(null);
      if (activeIssueId === deletedId) {
        setActiveIssueId(null);
      }
      pushToast('Issue deleted', 'success');
      await queryClient.invalidateQueries({ queryKey: ['issues'] });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to delete issue.', 'error');
    },
  });

  const issues = useMemo(
    () => (Array.isArray(issuesQuery.data?.items) ? issuesQuery.data.items : []),
    [issuesQuery.data],
  );

  const tabCounts = useMemo(() => {
    let open = 0;
    let resolved = 0;
    for (const issue of issues) {
      if (issue.status === 'open') open += 1;
      else if (issue.status === 'resolved') resolved += 1;
    }
    return { open, resolved, all: issues.length };
  }, [issues]);

  const filteredIssues = useMemo(() => {
    const normalizedQuery = debouncedSearch.trim().toLowerCase();
    return issues.filter((issue) => {
      if (statusTab !== 'all' && issue.status !== statusTab) {
        return false;
      }
      if (typeFilter !== 'all' && issue.issueType !== typeFilter) {
        return false;
      }
      if (!normalizedQuery) {
        return true;
      }
      const haystack = [
        issue.title,
        issue.providerId,
        issue.createdByUsername ?? '',
        issue.issueType,
      ]
        .join(' ')
        .toLowerCase();
      return haystack.includes(normalizedQuery);
    });
  }, [issues, statusTab, typeFilter, debouncedSearch]);

  const selectedSummary = useMemo(
    () => issues.find((entry) => entry.id === activeIssueId) ?? null,
    [issues, activeIssueId],
  );

  const threadIssue = activeIssueQuery.data ?? selectedSummary;
  const busy = statusMutation.isPending || deleteMutation.isPending;

  function handleReplySubmit(event: React.FormEvent) {
    event.preventDefault();
    if (!activeIssueId) {
      return;
    }
    const trimmed = replyText.trim();
    if (!trimmed) {
      return;
    }
    commentMutation.mutate({ id: activeIssueId, message: trimmed });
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
            const count = tabCounts[tab.id];
            return (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={active}
                onClick={() => setStatusTab(tab.id)}
                className={`inline-flex shrink-0 items-center gap-1.5 rounded-full px-3.5 py-1.5 text-xs font-semibold transition ${
                  active
                    ? 'bg-sky-600 text-white'
                    : 'border border-slate-700/70 bg-[#141c2f] text-slate-300 hover:text-white'
                }`}
              >
                {tab.label}
                <span
                  className={`rounded-full px-1.5 py-0.2 text-[10px] ${
                    active ? 'bg-white/20 text-white' : 'bg-slate-800 text-slate-400'
                  }`}
                >
                  {count}
                </span>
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
              onClick={() => setSearchInput('')}
              aria-label="Clear issue search"
              className="absolute top-1/2 right-2 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
            >
              <X className="h-3.5 w-3.5" aria-hidden="true" />
            </button>
          ) : null}
        </div>
      </div>

      <div className="scrollbar-thin flex flex-wrap items-center gap-1.5" aria-label="Issue type filter">
        <button
          type="button"
          onClick={() => setTypeFilter('all')}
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
              onClick={() => setTypeFilter(entry.value)}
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
      ) : issues.length === 0 ? (
        <EmptyState
          icon={AlertCircle}
          title="No issues reported"
          description="Playback, subtitle, and metadata issues reported by users will appear here."
        />
      ) : filteredIssues.length === 0 ? (
        <EmptyState
          icon={AlertCircle}
          title="No matching issues"
          description="Try another status tab, issue type filter, or search term."
          action={
            <button
              type="button"
              onClick={() => {
                setStatusTab('all');
                setTypeFilter('all');
                setSearchInput('');
              }}
              className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
            >
              Clear filters
            </button>
          }
        />
      ) : (
        <div className="space-y-3">
          {filteredIssues.map((issue) => {
            const detailPath = `/media/${encodeURIComponent(issue.mediaType)}/${encodeURIComponent(issue.providerId)}/${encodeURIComponent(issue.externalId)}`;
            const episodeScope = formatEpisodeScope(issue);
            const showAdultBadge = auth.effectiveAllowAdult && issue.isAdult;
            const timestampLabel = formatTimestamp(issue.updatedAt ?? issue.createdAt);

            return (
              <div
                key={issue.id}
                className="flex flex-col gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 transition hover:border-slate-700/80 md:flex-row md:items-center md:justify-between"
              >
                <div className="min-w-0 flex-1 space-y-1.5">
                  <div className="flex flex-wrap items-center gap-2">
                    <Link
                      to={detailPath}
                      className="truncate text-base font-semibold text-white transition hover:text-sky-300 focus:outline-none focus-visible:underline"
                    >
                      {issue.title}
                    </Link>
                    <Badge tone="neutral">{mediaDomainLabel(issue.mediaType)}</Badge>
                    <Badge tone={issueTypeTone(issue.issueType)}>
                      {issueTypeLabel(issue.issueType)}
                    </Badge>
                    {episodeScope ? <Badge tone="neutral">{episodeScope}</Badge> : null}
                    {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
                    <Badge tone={issue.status === 'resolved' ? 'emerald' : 'amber'}>
                      {issue.status === 'resolved' ? 'Resolved' : 'Open'}
                    </Badge>
                  </div>

                  <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-slate-400">
                    <span>{issue.providerId.toUpperCase()}</span>
                    {issue.createdByUsername ? <span>By {issue.createdByUsername}</span> : null}
                    {issue.resolvedByUsername && issue.status === 'resolved' ? (
                      <span>Resolved by {issue.resolvedByUsername}</span>
                    ) : null}
                    {timestampLabel ? <span>{timestampLabel}</span> : null}
                  </div>
                </div>

                <div className="flex flex-wrap items-center gap-2 md:shrink-0 md:justify-end">
                  <button
                    type="button"
                    onClick={() => {
                      setReplyText('');
                      setActiveIssueId(issue.id);
                    }}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800"
                  >
                    <MessageSquare className="h-3.5 w-3.5" aria-hidden="true" />
                    Comments ({issue.commentCount})
                  </button>

                  {isAdmin ? (
                    issue.status === 'open' ? (
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() => statusMutation.mutate({ id: issue.id, status: 'resolved' })}
                        className="inline-flex items-center gap-1.5 rounded-xl bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
                      >
                        <CheckCircle2 className="h-3.5 w-3.5" aria-hidden="true" />
                        Resolve
                      </button>
                    ) : (
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() => statusMutation.mutate({ id: issue.id, status: 'open' })}
                        className="inline-flex items-center gap-1.5 rounded-xl border border-amber-500/40 bg-amber-500/15 px-3 py-1.5 text-xs font-semibold text-amber-200 transition hover:bg-amber-500/25 disabled:opacity-50"
                      >
                        <RotateCcw className="h-3.5 w-3.5" aria-hidden="true" />
                        Reopen
                      </button>
                    )
                  ) : null}

                  {isAdmin ? (
                    <button
                      type="button"
                      disabled={busy}
                      onClick={() => setPendingDelete(issue)}
                      className="inline-flex items-center gap-1.5 rounded-xl bg-rose-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-rose-500 disabled:opacity-50"
                    >
                      <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
                      Delete
                    </button>
                  ) : null}
                </div>
              </div>
            );
          })}
        </div>
      )}

      <ModalDialog
        open={activeIssueId !== null}
        title={threadIssue?.title ?? 'Issue Comments'}
        subtitle={
          threadIssue
            ? `${mediaDomainLabel(threadIssue.mediaType)} • ${issueTypeLabel(threadIssue.issueType)}${
                formatEpisodeScope(threadIssue) ? ` • ${formatEpisodeScope(threadIssue)}` : ''
              }`
            : undefined
        }
        onClose={() => {
          setActiveIssueId(null);
          setReplyText('');
        }}
        maxWidthClass="max-w-2xl"
      >
        <div className="space-y-5">
          {threadIssue ? (
            <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-800 bg-[#0b0f19]/60 px-3.5 py-2.5">
              <div className="flex flex-wrap items-center gap-2">
                <Badge tone={threadIssue.status === 'resolved' ? 'emerald' : 'amber'}>
                  {threadIssue.status === 'resolved' ? 'Resolved' : 'Open'}
                </Badge>
                {auth.effectiveAllowAdult && threadIssue.isAdult ? (
                  <Badge tone="rose">18+</Badge>
                ) : null}
                <Link
                  to={`/media/${encodeURIComponent(threadIssue.mediaType)}/${encodeURIComponent(threadIssue.providerId)}/${encodeURIComponent(threadIssue.externalId)}`}
                  className="text-xs font-medium text-sky-300 hover:text-sky-200 hover:underline"
                >
                  Open media page
                </Link>
              </div>
            </div>
          ) : null}

          {activeIssueQuery.isLoading ? (
            <LoadingState label="Loading comments…" className="py-8" />
          ) : activeIssueQuery.isError ? (
            <QueryErrorBanner
              error={activeIssueQuery.error}
              fallbackMessage="Unable to load issue comments."
              onRetry={() => void activeIssueQuery.refetch()}
            />
          ) : (
            <div className="space-y-3">
              {(activeIssueQuery.data?.comments ?? []).length === 0 ? (
                <p className="text-sm text-slate-400">No comments yet.</p>
              ) : (
                (activeIssueQuery.data?.comments ?? []).map((comment) => {
                  const author = comment.displayName || comment.username || 'Deleted user';
                  const createdLabel = formatTimestamp(comment.createdAt);
                  return (
                    <div
                      key={comment.id}
                      className="rounded-xl border border-slate-800 bg-[#0b0f19]/70 p-3.5"
                    >
                      <div className="flex flex-wrap items-center justify-between gap-2 text-xs text-slate-400">
                        <span className="font-semibold text-slate-200">{author}</span>
                        {createdLabel ? <span>{createdLabel}</span> : null}
                      </div>
                      <p className="mt-1.5 whitespace-pre-wrap text-sm leading-relaxed text-slate-200">
                        {comment.message}
                      </p>
                    </div>
                  );
                })
              )}
            </div>
          )}

          <form onSubmit={handleReplySubmit} className="space-y-3 border-t border-slate-800 pt-4">
            <label htmlFor="issue-reply-input" className="block text-xs font-semibold text-slate-300">
              Reply
            </label>
            <textarea
              id="issue-reply-input"
              aria-label="Reply"
              rows={3}
              maxLength={MAX_COMMENT_LENGTH}
              value={replyText}
              onChange={(event) => setReplyText(event.target.value)}
              placeholder="Write a comment or status update…"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2.5 text-sm text-white placeholder-slate-500 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
            />
            <div className="flex items-center justify-between gap-3">
              <span className="text-[11px] text-slate-500">
                {replyText.length}/{MAX_COMMENT_LENGTH}
              </span>
              <button
                type="submit"
                disabled={commentMutation.isPending || replyText.trim().length === 0}
                className="inline-flex items-center gap-1.5 rounded-xl bg-sky-600 px-4 py-2 text-xs font-semibold text-white transition hover:bg-sky-500 disabled:opacity-50"
              >
                <Send className="h-3.5 w-3.5" aria-hidden="true" />
                Post Comment
              </button>
            </div>
          </form>
        </div>
      </ModalDialog>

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
