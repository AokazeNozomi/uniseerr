import { formatTimestamp } from '@uniseerr/arr-ui/primitives';
import { CheckCircle2, MessageSquare, RotateCcw, Trash2 } from 'lucide-react';
import { Link } from 'react-router-dom';
import {
  issueTypeLabel,
  type IssueStatus,
  type IssueType,
  type MediaIssue,
} from '../../core/api/issues';
import { buildMediaDetailPath, mediaDomainLabel } from '../../core/api/types';
import { Badge } from '../../core/ui/Badge';

export function formatEpisodeScope(
  issue: Pick<MediaIssue, 'problemSeason' | 'problemEpisode'>,
): string | null {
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

export function IssueRow({
  issue,
  isAdmin,
  effectiveAllowAdult,
  busy,
  onOpenComments,
  onSetStatus,
  onDelete,
}: {
  issue: MediaIssue;
  isAdmin: boolean;
  effectiveAllowAdult: boolean;
  busy: boolean;
  onOpenComments: () => void;
  onSetStatus: (status: IssueStatus) => void;
  onDelete: () => void;
}) {
  const detailPath = buildMediaDetailPath(issue);
  const episodeScope = formatEpisodeScope(issue);
  const showAdultBadge = effectiveAllowAdult && issue.isAdult;
  const timestampLabel = formatTimestamp(issue.updatedAt ?? issue.createdAt);

  return (
    <div className="flex flex-col gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 transition hover:border-slate-700/80 md:flex-row md:items-center md:justify-between">
      <div className="min-w-0 flex-1 space-y-1.5">
        <div className="flex flex-wrap items-center gap-2">
          <Link
            to={detailPath}
            className="truncate text-base font-semibold text-white transition hover:text-sky-300 focus:outline-none focus-visible:underline"
          >
            {issue.title}
          </Link>
          <Badge tone="neutral">{mediaDomainLabel(issue.mediaType)}</Badge>
          <Badge tone={issueTypeTone(issue.issueType)}>{issueTypeLabel(issue.issueType)}</Badge>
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
          onClick={onOpenComments}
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
              onClick={() => onSetStatus('resolved')}
              className="inline-flex items-center gap-1.5 rounded-xl bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
            >
              <CheckCircle2 className="h-3.5 w-3.5" aria-hidden="true" />
              Resolve
            </button>
          ) : (
            <button
              type="button"
              disabled={busy}
              onClick={() => onSetStatus('open')}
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
            onClick={onDelete}
            className="inline-flex items-center gap-1.5 rounded-xl bg-rose-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-rose-500 disabled:opacity-50"
          >
            <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
            Delete
          </button>
        ) : null}
      </div>
    </div>
  );
}
