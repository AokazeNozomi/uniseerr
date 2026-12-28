import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { Check, ExternalLink, Loader2, Send, Sparkles } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  mediaDomainLabel,
  mediaItemKey,
  safeCoverUrl,
  safeExternalUrl,
  type MediaDetail,
  type MediaItem,
  type ReleaseOption,
} from '../../core/api/types';
import { AvailabilityBadge, Badge } from '../../core/ui/Badge';
import { ModalDialog } from '../../core/ui/ModalDialog';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';

export function MediaDetailModal({
  item,
  effectiveAllowAdult,
  onClose,
}: {
  item: MediaItem | null;
  effectiveAllowAdult: boolean;
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [selectedReleaseId, setSelectedReleaseId] = useState<string>('');
  const [note, setNote] = useState('');
  const activeItemKeyRef = useRef<string | null>(item ? mediaItemKey(item) : null);

  useEffect(() => {
    activeItemKeyRef.current = item ? mediaItemKey(item) : null;
    setSelectedReleaseId('');
    setNote('');
  }, [item?.mediaType, item?.providerId, item?.externalId]);

  const detailQuery = useQuery({
    queryKey: ['media-detail', item?.mediaType, item?.providerId, item?.externalId],
    enabled: Boolean(item),
    queryFn: () =>
      apiFetch<MediaDetail>(
        `/api/v1/discover/${encodeURIComponent(item!.mediaType)}/${encodeURIComponent(item!.providerId)}/${encodeURIComponent(item!.externalId)}`,
      ),
  });

  const detail: MediaDetail | null = item ? { ...item, ...detailQuery.data } : null;
  const shouldFetchReleases = Boolean(
    detail &&
      (detail.supportsReleasePicker ||
        detail.mediaType === 'manga' ||
        detail.mediaType === 'audio'),
  );

  const releasesQuery = useQuery({
    queryKey: ['media-releases', item?.mediaType, item?.providerId, item?.externalId],
    enabled: shouldFetchReleases,
    queryFn: () => {
      const searchSuffix = item?.title
        ? `?query=${encodeURIComponent(item.title)}`
        : '';
      return apiFetch<{ releases: ReleaseOption[] }>(
        `/api/v1/discover/${encodeURIComponent(item!.mediaType)}/${encodeURIComponent(item!.providerId)}/${encodeURIComponent(item!.externalId)}/releases${searchSuffix}`,
      );
    },
    retry: false,
  });

  const releases = releasesQuery.data?.releases ?? [];

  const requestMutation = useMutation({
    mutationFn: ({
      snapshot,
      chosenRelease,
      submittedNote,
    }: {
      submittedKey: string;
      snapshot: MediaDetail;
      chosenRelease: ReleaseOption | undefined;
      submittedNote: string;
    }) =>
      apiFetch('/api/v1/requests', {
        method: 'POST',
        body: JSON.stringify({
          mediaType: snapshot.mediaType,
          providerId: snapshot.providerId,
          externalId: snapshot.externalId,
          title: snapshot.title,
          coverUrl: snapshot.coverUrl,
          isAdult: snapshot.isAdult ?? false,
          releaseId: chosenRelease?.id,
          targetInstanceId: chosenRelease?.instanceId,
          note: submittedNote || undefined,
        }),
      }),
    onSuccess: async (_data, variables) => {
      pushToast(`Requested "${variables.snapshot.title}"`, 'success');
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['search'] }),
        queryClient.invalidateQueries({ queryKey: ['media-detail'] }),
      ]);
      if (activeItemKeyRef.current === variables.submittedKey) {
        onClose();
      }
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to submit request.',
        'error',
      );
    },
  });

  if (!detail) {
    return null;
  }

  const showAdultBadge = effectiveAllowAdult && detail.isAdult === true;
  const mediaLinks = (detail.mediaServerLinks ?? [])
    .map((link) => ({ ...link, safeUrl: safeExternalUrl(link.url) }))
    .filter((link): link is typeof link & { safeUrl: string } => Boolean(link.safeUrl));

  return (
    <ModalDialog open={Boolean(item)} title={detail.title} onClose={onClose} maxWidthClass="max-w-4xl">
      <div className="grid gap-6 md:grid-cols-[220px_1fr]">
        <div className="overflow-hidden rounded-xl border border-slate-700/60 bg-slate-900">
          <img
            src={safeCoverUrl(detail)}
            alt={detail.title}
            className="aspect-[2/3] w-full object-cover"
          />
        </div>

        <div className="space-y-5">
          <div className="flex flex-wrap items-center gap-2">
            <Badge tone="neutral">{mediaDomainLabel(detail.mediaType)}</Badge>
            <Badge tone="indigo">{detail.providerId.toUpperCase()}</Badge>
            {detail.year ? <Badge tone="neutral">{detail.year}</Badge> : null}
            {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
            <AvailabilityBadge status={detail.availabilityStatus} />
          </div>

          {detail.creator ? (
            <p className="text-sm text-slate-300">
              <span className="text-slate-500">Creator:</span> {detail.creator}
            </p>
          ) : null}

          <p className="text-sm leading-relaxed text-slate-300">
            {detail.overview || 'No description provided by this catalog provider.'}
          </p>

          {mediaLinks.length > 0 ? (
            <div className="space-y-2">
              <h3 className="text-xs font-semibold uppercase tracking-wider text-slate-400">
                Open in Media Server
              </h3>
              <div className="flex flex-wrap gap-2">
                {mediaLinks.map((link) => (
                  <a
                    key={`${link.service}-${link.safeUrl}`}
                    href={link.safeUrl}
                    target="_blank"
                    rel="noreferrer noopener"
                    className="inline-flex items-center gap-1.5 rounded-xl border border-emerald-500/40 bg-emerald-500/15 px-3 py-1.5 text-xs font-medium text-emerald-200 transition hover:bg-emerald-500/25"
                  >
                    <ExternalLink className="h-3.5 w-3.5" aria-hidden="true" />
                    {link.label}
                  </a>
                ))}
              </div>
            </div>
          ) : null}

          {detailQuery.isLoading || releasesQuery.isLoading ? (
            <div className="flex items-center gap-2 text-xs text-slate-400">
              <Loader2 className="h-3.5 w-3.5 animate-spin" />
              Loading details and available releases…
            </div>
          ) : null}

          {detailQuery.isError ? (
            <QueryErrorBanner
              error={detailQuery.error}
              fallbackMessage="Unable to load catalog details."
              onRetry={() => void detailQuery.refetch()}
            />
          ) : null}

          {releasesQuery.isError ? (
            <QueryErrorBanner
              error={releasesQuery.error}
              fallbackMessage="Unable to load available releases."
              onRetry={() => void releasesQuery.refetch()}
            />
          ) : null}

          {releases.length > 0 ? (
            <div className="space-y-2">
              <h3 className="text-xs font-semibold uppercase tracking-wider text-slate-400">
                Select Release (Optional)
              </h3>
              <div className="max-h-48 space-y-2 overflow-y-auto pr-1">
                {releases.map((release) => {
                  const selected = selectedReleaseId === release.id;
                  return (
                    <button
                      key={release.id}
                      type="button"
                      onClick={() => setSelectedReleaseId(selected ? '' : release.id)}
                      className={`flex w-full items-start justify-between gap-3 rounded-xl border p-3 text-left text-xs transition ${
                        selected
                          ? 'border-indigo-400 bg-indigo-500/20 text-white'
                          : 'border-slate-700/70 bg-[#0b0f19]/70 text-slate-300 hover:border-slate-600'
                      }`}
                    >
                      <div className="min-w-0">
                        <p className="truncate font-medium">{release.title}</p>
                        <div className="mt-1 flex flex-wrap gap-2 text-[11px] text-slate-400">
                          {release.format ? <span>{release.format}</span> : null}
                          {release.sizeLabel ? <span>{release.sizeLabel}</span> : null}
                          {release.instanceName ? <span>{release.instanceName}</span> : null}
                        </div>
                      </div>
                      {selected ? <Check className="h-4 w-4 shrink-0 text-indigo-300" /> : null}
                    </button>
                  );
                })}
              </div>
            </div>
          ) : null}

          <div className="space-y-2">
            <label htmlFor="request-note" className="block text-xs font-medium text-slate-400">
              Note for admin (optional)
            </label>
            <input
              id="request-note"
              type="text"
              value={note}
              onChange={(event) => setNote(event.target.value)}
              placeholder="Preferred edition, language, or note…"
              className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-indigo-500 focus:outline-none focus:ring-2 focus:ring-indigo-500/30"
            />
          </div>

          <div className="flex flex-wrap items-center justify-end gap-3 border-t border-slate-800 pt-4">
            <button
              type="button"
              onClick={onClose}
              className="rounded-xl border border-slate-700 px-4 py-2 text-sm font-medium text-slate-300 transition hover:bg-slate-800 hover:text-white"
            >
              Close
            </button>
            {detail.availabilityStatus === 'available' ? (
              <span className="inline-flex items-center gap-1.5 rounded-xl bg-emerald-500/20 px-4 py-2 text-sm font-semibold text-emerald-200">
                <Sparkles className="h-4 w-4" />
                Already Available
              </span>
            ) : (
              <button
                type="button"
                disabled={requestMutation.isPending}
                onClick={() =>
                  requestMutation.mutate({
                    submittedKey: mediaItemKey(detail),
                    snapshot: detail,
                    chosenRelease: releases.find((entry) => entry.id === selectedReleaseId),
                    submittedNote: note.trim(),
                  })
                }
                className="inline-flex items-center gap-2 rounded-xl bg-indigo-600 px-5 py-2 text-sm font-semibold text-white transition hover:bg-indigo-500 disabled:opacity-60"
              >
                {requestMutation.isPending ? (
                  <Loader2 className="h-4 w-4 animate-spin" />
                ) : (
                  <Send className="h-4 w-4" />
                )}
                Request
              </button>
            )}
          </div>
        </div>
      </div>
    </ModalDialog>
  );
}
