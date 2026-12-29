import { useMutation, useQueryClient } from '@tanstack/react-query';
import { Modal, useToast } from '@uniseerr/arr-ui/primitives';
import { Flag, Loader2 } from 'lucide-react';
import { useState } from 'react';
import { ApiError } from '../../core/api/client';
import { createIssue, ISSUE_TYPES, type IssueType } from '../../core/api/issues';
import { queryKeys } from '../../core/api/queryKeys';
import type { MediaDetail } from '../../core/api/types';

export function ReportIssueModal({
  open,
  detail,
  isEpisodic,
  onClose,
}: {
  open: boolean;
  detail: MediaDetail;
  isEpisodic: boolean;
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [issueType, setIssueType] = useState<IssueType>('video');
  const [problemSeason, setProblemSeason] = useState('');
  const [problemEpisode, setProblemEpisode] = useState('');
  const [issueMessage, setIssueMessage] = useState('');

  const issueMutation = useMutation({
    mutationFn: () => {
      const seasonRaw = isEpisodic ? problemSeason.trim() : '';
      const episodeRaw = isEpisodic ? problemEpisode.trim() : '';
      const parsedSeason = seasonRaw ? Number.parseInt(seasonRaw, 10) : undefined;
      const parsedEpisode = episodeRaw ? Number.parseInt(episodeRaw, 10) : undefined;
      return createIssue({
        mediaType: detail.mediaType,
        providerId: detail.providerId,
        externalId: detail.externalId,
        title: detail.title,
        isAdult: detail.isAdult ?? false,
        issueType,
        ...(parsedSeason && parsedSeason > 0 ? { problemSeason: parsedSeason } : {}),
        ...(parsedEpisode && parsedEpisode > 0 ? { problemEpisode: parsedEpisode } : {}),
        message: issueMessage.trim(),
      });
    },
    onSuccess: async () => {
      pushToast(`Issue reported for "${detail.title}"`, 'success');
      setIssueType('video');
      setProblemSeason('');
      setProblemEpisode('');
      setIssueMessage('');
      onClose();
      await queryClient.invalidateQueries({ queryKey: queryKeys.issuesAll });
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to report issue.', 'error');
    },
  });

  return (
    <Modal
      open={open}
      title="Report Issue"
      subtitle={detail.title}
      maxWidthClass="max-w-lg"
      dismissible={!issueMutation.isPending}
      onClose={() => {
        if (!issueMutation.isPending) {
          onClose();
        }
      }}
    >
      <form
        className="space-y-4"
        onSubmit={(event) => {
          event.preventDefault();
          if (!issueMessage.trim()) {
            return;
          }
          issueMutation.mutate();
        }}
      >
        <div>
          <label
            htmlFor="issue-type-select"
            className="mb-1.5 block text-xs font-medium text-slate-300"
          >
            Issue Type
          </label>
          <select
            id="issue-type-select"
            value={issueType}
            onChange={(event) => setIssueType(event.target.value as IssueType)}
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          >
            {ISSUE_TYPES.map((entry) => (
              <option key={entry.value} value={entry.value}>
                {entry.label}
              </option>
            ))}
          </select>
        </div>

        {isEpisodic ? (
          <div className="grid grid-cols-2 gap-3">
            <div>
              <label
                htmlFor="issue-problem-season"
                className="mb-1.5 block text-xs font-medium text-slate-300"
              >
                Season (optional)
              </label>
              <input
                id="issue-problem-season"
                type="number"
                min={1}
                step={1}
                value={problemSeason}
                onChange={(event) => setProblemSeason(event.target.value)}
                placeholder="e.g. 1"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>

            <div>
              <label
                htmlFor="issue-problem-episode"
                className="mb-1.5 block text-xs font-medium text-slate-300"
              >
                Episode (optional)
              </label>
              <input
                id="issue-problem-episode"
                type="number"
                min={1}
                step={1}
                value={problemEpisode}
                onChange={(event) => setProblemEpisode(event.target.value)}
                placeholder="e.g. 4"
                className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
              />
            </div>
          </div>
        ) : null}

        <div>
          <label
            htmlFor="issue-message"
            className="mb-1.5 block text-xs font-medium text-slate-300"
          >
            Description
          </label>
          <textarea
            id="issue-message"
            required
            rows={3}
            value={issueMessage}
            onChange={(event) => setIssueMessage(event.target.value)}
            placeholder="Describe the playback, subtitle, or audio issue..."
            className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
        </div>

        <div className="flex items-center justify-end gap-2 pt-2">
          <button
            type="button"
            disabled={issueMutation.isPending}
            onClick={onClose}
            className="rounded-xl border border-slate-700 bg-slate-800/80 px-4 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-700 disabled:opacity-60"
          >
            Cancel
          </button>
          <button
            type="submit"
            disabled={issueMutation.isPending || !issueMessage.trim()}
            className="inline-flex items-center gap-2 rounded-xl bg-rose-600 px-4 py-2 text-sm font-semibold text-white transition hover:bg-rose-500 disabled:opacity-60"
          >
            {issueMutation.isPending ? (
              <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
            ) : (
              <Flag className="h-4 w-4" aria-hidden="true" />
            )}
            Submit Issue
          </button>
        </div>
      </form>
    </Modal>
  );
}
