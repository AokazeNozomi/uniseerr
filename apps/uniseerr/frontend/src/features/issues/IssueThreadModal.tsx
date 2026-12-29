import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { formatTimestamp, Modal, useToast } from '@uniseerr/arr-ui/primitives';
import { Send } from 'lucide-react';
import { useState, type FormEvent } from 'react';
import { Link } from 'react-router-dom';
import { ApiError } from '../../core/api/client';
import { addIssueComment, getIssue, issueTypeLabel, type MediaIssue } from '../../core/api/issues';
import { queryKeys } from '../../core/api/queryKeys';
import { buildMediaDetailPath, mediaDomainLabel } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { formatEpisodeScope } from './IssueRow';

const MAX_COMMENT_LENGTH = 2000;

export function IssueThreadModal({
  issueId,
  summary,
  effectiveAllowAdult,
  statusBusy,
  onClose,
}: {
  issueId: string;
  summary: MediaIssue | null;
  effectiveAllowAdult: boolean;
  statusBusy: boolean;
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [replyText, setReplyText] = useState('');

  const activeIssueQuery = useQuery({
    queryKey: queryKeys.issue(issueId),
    queryFn: ({ signal }) => getIssue(issueId, signal),
  });

  const commentMutation = useMutation({
    mutationFn: (message: string) => addIssueComment(issueId, message),
    onSuccess: async () => {
      setReplyText('');
      pushToast('Comment posted', 'success');
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: queryKeys.issue(issueId) }),
        queryClient.invalidateQueries({ queryKey: queryKeys.issuesAll }),
      ]);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to post comment.', 'error');
    },
  });

  const threadIssue = activeIssueQuery.data ?? summary;

  function handleReplySubmit(event: FormEvent) {
    event.preventDefault();
    const trimmed = replyText.trim();
    if (!trimmed) {
      return;
    }
    commentMutation.mutate(trimmed);
  }

  return (
    <Modal
      open
      title={threadIssue?.title ?? 'Issue Comments'}
      subtitle={
        threadIssue
          ? `${mediaDomainLabel(threadIssue.mediaType)} • ${issueTypeLabel(threadIssue.issueType)}${
              formatEpisodeScope(threadIssue) ? ` • ${formatEpisodeScope(threadIssue)}` : ''
            }`
          : undefined
      }
      onClose={onClose}
      dismissible={!commentMutation.isPending && !statusBusy}
      maxWidthClass="max-w-2xl"
    >
      <div className="space-y-5">
        {threadIssue ? (
          <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-slate-800 bg-[#0b0f19]/60 px-3.5 py-2.5">
            <div className="flex flex-wrap items-center gap-2">
              <Badge tone={threadIssue.status === 'resolved' ? 'emerald' : 'amber'}>
                {threadIssue.status === 'resolved' ? 'Resolved' : 'Open'}
              </Badge>
              {effectiveAllowAdult && threadIssue.isAdult ? <Badge tone="rose">18+</Badge> : null}
              <Link
                to={buildMediaDetailPath(threadIssue)}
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
    </Modal>
  );
}
