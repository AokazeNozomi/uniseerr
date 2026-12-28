import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  BookOpen,
  Check,
  ChevronDown,
  ChevronUp,
  ExternalLink,
  Film,
  Headphones,
  Loader2,
  Maximize2,
  MessageSquarePlus,
  Send,
  Sparkles,
  Tv,
} from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { useLocation, useNavigate, useParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  MEDIA_DOMAINS,
  mediaDomainLabel,
  mediaItemKey,
  safeCoverUrl,
  safeExternalUrl,
  type MediaDetail,
  type MediaDomain,
  type MediaItem,
  type ReleaseOption,
} from '../../core/api/types';
import { AvailabilityBadge, Badge } from '../../core/ui/Badge';
import { ImageLightbox } from '../../core/ui/ImageLightbox';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { useToast } from '../../core/ui/ToastProvider';

function parseMediaDomain(raw: string | undefined): MediaDomain | null {
  if (!raw) {
    return null;
  }
  const normalized = raw.trim().toLowerCase();
  return MEDIA_DOMAINS.find((entry) => entry.value === normalized)?.value ?? null;
}

function DomainIcon({ mediaType }: { mediaType: MediaDomain }) {
  switch (mediaType) {
    case 'movie':
      return <Film className="h-10 w-10 text-slate-500" aria-hidden="true" />;
    case 'tv':
      return <Tv className="h-10 w-10 text-slate-500" aria-hidden="true" />;
    case 'anime':
      return <Sparkles className="h-10 w-10 text-slate-500" aria-hidden="true" />;
    case 'manga':
      return <BookOpen className="h-10 w-10 text-slate-500" aria-hidden="true" />;
    case 'audio':
      return <Headphones className="h-10 w-10 text-slate-500" aria-hidden="true" />;
  }
}

export function MediaDetailPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const navigate = useNavigate();
  const location = useLocation();
  const params = useParams<{ mediaType: string; providerId: string; externalId: string }>();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const parsedMediaType = parseMediaDomain(params.mediaType);
  const providerId = params.providerId ?? '';
  const externalId = params.externalId ?? '';
  const hasValidRoute = Boolean(parsedMediaType && providerId && externalId);
  const currentKey = hasValidRoute
    ? mediaItemKey({ mediaType: parsedMediaType!, providerId, externalId })
    : '';

  const locationState = location.state as { item?: MediaItem } | null;
  const seedItem =
    locationState?.item && hasValidRoute && mediaItemKey(locationState.item) === currentKey
      ? locationState.item
      : undefined;

  const [selectedReleaseId, setSelectedReleaseId] = useState('');
  const [note, setNote] = useState('');
  const [noteExpanded, setNoteExpanded] = useState(false);
  const [releasesExpanded, setReleasesExpanded] = useState(false);
  const [lightboxOpen, setLightboxOpen] = useState(false);
  const [coverFailed, setCoverFailed] = useState(false);
  const activeKeyRef = useRef(currentKey);

  useEffect(() => {
    activeKeyRef.current = currentKey;
    setSelectedReleaseId('');
    setNote('');
    setNoteExpanded(false);
    setReleasesExpanded(false);
    setLightboxOpen(false);
    setCoverFailed(false);
  }, [currentKey]);

  const detailQuery = useQuery({
    queryKey: ['media-detail', parsedMediaType, providerId, externalId],
    enabled: hasValidRoute,
    queryFn: () =>
      apiFetch<MediaDetail>(
        `/api/v1/discover/${encodeURIComponent(parsedMediaType!)}/${encodeURIComponent(providerId)}/${encodeURIComponent(externalId)}`,
      ),
  });

  const detail: MediaDetail | null = detailQuery.data
    ? { ...seedItem, ...detailQuery.data }
    : seedItem
      ? { ...seedItem }
      : null;

  const releasesQuery = useQuery({
    queryKey: ['media-releases', parsedMediaType, providerId, externalId],
    enabled: hasValidRoute && releasesExpanded,
    queryFn: () => {
      const searchSuffix = detail?.title ? `?query=${encodeURIComponent(detail.title)}` : '';
      return apiFetch<{ releases: ReleaseOption[] }>(
        `/api/v1/discover/${encodeURIComponent(parsedMediaType!)}/${encodeURIComponent(providerId)}/${encodeURIComponent(externalId)}/releases${searchSuffix}`,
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
      if (activeKeyRef.current === variables.submittedKey) {
        setNote('');
        setNoteExpanded(false);
        setSelectedReleaseId('');
      }
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['requests'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['catalog-browse'] }),
        queryClient.invalidateQueries({ queryKey: ['search'] }),
        queryClient.invalidateQueries({ queryKey: ['media-detail'] }),
      ]);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to submit request.',
        'error',
      );
    },
  });

  function handleBack() {
    if (window.history.length > 1) {
      navigate(-1);
    } else {
      navigate('/');
    }
  }

  if (!hasValidRoute) {
    return (
      <div className="space-y-4">
        <button
          type="button"
          onClick={() => navigate('/')}
          className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-sm text-slate-200 transition hover:bg-slate-800"
        >
          <ArrowLeft className="h-4 w-4" aria-hidden="true" />
          Back to Discover
        </button>
        <QueryErrorBanner
          error={new Error('Invalid media route.')}
          fallbackMessage="Invalid media route."
          onRetry={() => navigate('/')}
        />
      </div>
    );
  }

  if (detailQuery.isLoading && !detail) {
    return (
      <div className="space-y-6">
        <div className="h-9 w-24 animate-pulse rounded-xl bg-slate-800/80" />
        <div className="grid gap-8 rounded-3xl border border-slate-800 bg-[#141c2f]/60 p-6 md:grid-cols-[240px_1fr] md:p-8">
          <div className="aspect-[2/3] w-full animate-pulse rounded-2xl bg-slate-800/80" />
          <div className="space-y-4 py-2">
            <div className="h-8 w-2/3 animate-pulse rounded bg-slate-800/80" />
            <div className="flex gap-2">
              <div className="h-6 w-16 animate-pulse rounded-full bg-slate-800/70" />
              <div className="h-6 w-20 animate-pulse rounded-full bg-slate-800/70" />
            </div>
            <div className="h-24 w-full animate-pulse rounded bg-slate-800/60" />
          </div>
        </div>
      </div>
    );
  }

  if (detailQuery.isError && !detail) {
    return (
      <div className="space-y-4">
        <button
          type="button"
          onClick={handleBack}
          className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-sm text-slate-200 transition hover:bg-slate-800"
        >
          <ArrowLeft className="h-4 w-4" aria-hidden="true" />
          Back
        </button>
        <QueryErrorBanner
          error={detailQuery.error}
          fallbackMessage="Unable to load title details."
          onRetry={() => void detailQuery.refetch()}
        />
      </div>
    );
  }

  if (!detail) {
    return null;
  }

  const coverSrc = safeCoverUrl(detail);
  const isAudio = detail.mediaType === 'audio';
  const showAdultBadge = auth.effectiveAllowAdult && detail.isAdult === true;
  const isAvailable = detail.availabilityStatus === 'available';

  const mediaLinks = (detail.mediaServerLinks ?? [])
    .map((link) => ({ ...link, safeUrl: safeExternalUrl(link.url) }))
    .filter((link): link is typeof link & { safeUrl: string } => Boolean(link.safeUrl));

  const fallbackPlaybackUrl = safeExternalUrl(detail.playbackUrl);
  const primaryServerLinks =
    mediaLinks.length > 0
      ? mediaLinks
      : fallbackPlaybackUrl
        ? [{ label: 'Open in Media Server', service: 'media-server', url: fallbackPlaybackUrl, safeUrl: fallbackPlaybackUrl }]
        : [];

  return (
    <div className="space-y-6">
      <button
        type="button"
        onClick={handleBack}
        className="inline-flex items-center gap-2 rounded-xl border border-slate-800 bg-[#141c2f]/80 px-3.5 py-1.5 text-sm font-medium text-slate-300 transition hover:border-slate-700 hover:bg-[#1c263f] hover:text-white"
      >
        <ArrowLeft className="h-4 w-4" aria-hidden="true" />
        Back
      </button>

      <section className="relative overflow-hidden rounded-3xl border border-slate-800/90 bg-[#0f1524] shadow-2xl">
        {!coverFailed ? (
          <>
            <img
              src={coverSrc}
              alt=""
              aria-hidden="true"
              className="pointer-events-none absolute inset-0 h-full w-full scale-110 object-cover opacity-25 blur-3xl"
            />
            <div className="pointer-events-none absolute inset-0 bg-gradient-to-t from-[#0b0f19] via-[#0b0f19]/80 to-[#0b0f19]/45" />
          </>
        ) : null}

        <div className="relative grid gap-6 p-5 sm:p-8 md:grid-cols-[240px_1fr] md:gap-8">
          <button
            type="button"
            disabled={coverFailed}
            onClick={() => setLightboxOpen(true)}
            aria-label={`Preview artwork for ${detail.title}`}
            className="group relative mx-auto w-48 overflow-hidden rounded-2xl border border-slate-700/70 bg-[#141c2f] shadow-2xl focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400 disabled:cursor-default sm:w-56 md:mx-0 md:w-full"
          >
            {!coverFailed ? (
              isAudio ? (
                <div className="relative aspect-[2/3] w-full overflow-hidden">
                  <img
                    src={coverSrc}
                    alt=""
                    aria-hidden="true"
                    className="h-full w-full scale-110 object-cover opacity-55 blur-xl"
                  />
                  <div className="absolute inset-0 bg-[#0b0f19]/45" />
                  <div className="absolute inset-0 flex items-center justify-center p-4">
                    <img
                      src={coverSrc}
                      alt={detail.title}
                      onError={() => setCoverFailed(true)}
                      className="aspect-square w-full rounded-xl object-cover shadow-2xl"
                    />
                  </div>
                </div>
              ) : (
                <img
                  src={coverSrc}
                  alt={detail.title}
                  onError={() => setCoverFailed(true)}
                  className="aspect-[2/3] w-full object-cover"
                />
              )
            ) : (
              <div className="flex aspect-[2/3] w-full flex-col items-center justify-center gap-3 bg-gradient-to-br from-slate-800/80 to-[#0b0f19] p-6">
                <DomainIcon mediaType={detail.mediaType} />
              </div>
            )}

            {!coverFailed ? (
              <span className="pointer-events-none absolute right-2.5 bottom-2.5 rounded-lg bg-slate-950/75 p-1.5 text-slate-200 opacity-0 backdrop-blur transition group-hover:opacity-100">
                <Maximize2 className="h-3.5 w-3.5" aria-hidden="true" />
              </span>
            ) : null}
          </button>

          <div className="flex min-w-0 flex-col justify-between gap-6">
            <div className="space-y-4">
              <div className="space-y-1.5">
                <h1 className="text-3xl font-bold tracking-tight text-white sm:text-4xl">
                  {detail.title}
                </h1>
                {detail.subtitle ? (
                  <p className="text-sm text-slate-300">{detail.subtitle}</p>
                ) : null}
              </div>

              <div className="flex flex-wrap items-center gap-2">
                <Badge tone="neutral">{mediaDomainLabel(detail.mediaType)}</Badge>
                {detail.year ? <Badge tone="neutral">{detail.year}</Badge> : null}
                {detail.durationMinutes ? (
                  <Badge tone="neutral">{detail.durationMinutes} min</Badge>
                ) : null}
                {detail.pageCount ? <Badge tone="neutral">{detail.pageCount} pages</Badge> : null}
                {typeof detail.rating === 'number' ? (
                  <Badge tone="sky">{detail.rating.toFixed(1)}</Badge>
                ) : null}
                {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
                <AvailabilityBadge status={detail.availabilityStatus} />
              </div>

              {detail.creator ? (
                <p className="text-sm text-slate-300">
                  <span className="text-slate-400">By</span>{' '}
                  <span className="font-medium text-white">{detail.creator}</span>
                </p>
              ) : null}

              <p className="max-w-3xl text-sm leading-relaxed text-slate-200 sm:text-base">
                {detail.overview || 'No synopsis available for this title.'}
              </p>

              {detail.genres && detail.genres.length > 0 ? (
                <div className="flex flex-wrap gap-1.5">
                  {detail.genres.map((genre) => (
                    <span
                      key={genre}
                      className="rounded-lg border border-slate-700/70 bg-slate-900/60 px-2.5 py-0.5 text-xs text-slate-300"
                    >
                      {genre}
                    </span>
                  ))}
                </div>
              ) : null}
            </div>

            <div className="space-y-4">
              {detailQuery.isError ? (
                <QueryErrorBanner
                  error={detailQuery.error}
                  fallbackMessage="Unable to refresh title details."
                  onRetry={() => void detailQuery.refetch()}
                />
              ) : null}

              <div className="flex flex-wrap items-center gap-3">
                {primaryServerLinks.map((link, index) => (
                  <a
                    key={`${link.service}-${link.safeUrl}`}
                    href={link.safeUrl}
                    target="_blank"
                    rel="noreferrer noopener"
                    className={`inline-flex items-center gap-2 rounded-xl px-5 py-2.5 text-sm font-semibold transition ${
                      index === 0 && isAvailable
                        ? 'bg-emerald-600 text-white shadow-lg shadow-emerald-950/50 hover:bg-emerald-500'
                        : 'border border-emerald-500/40 bg-emerald-500/15 text-emerald-200 hover:bg-emerald-500/25'
                    }`}
                  >
                    <ExternalLink className="h-4 w-4" aria-hidden="true" />
                    {link.label}
                  </a>
                ))}

                {!isAvailable ? (
                  <button
                    type="button"
                    disabled={requestMutation.isPending}
                    onClick={() =>
                      requestMutation.mutate({
                        submittedKey: currentKey,
                        snapshot: detail,
                        chosenRelease: releases.find((entry) => entry.id === selectedReleaseId),
                        submittedNote: isAdmin ? '' : note.trim(),
                      })
                    }
                    className="inline-flex items-center gap-2 rounded-xl bg-sky-600 px-5 py-2.5 text-sm font-semibold text-white shadow-lg shadow-sky-950/50 transition hover:bg-sky-500 disabled:opacity-60"
                  >
                    {requestMutation.isPending ? (
                      <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
                    ) : (
                      <Send className="h-4 w-4" aria-hidden="true" />
                    )}
                    Request
                  </button>
                ) : null}

                {!isAdmin && !isAvailable ? (
                  <button
                    type="button"
                    aria-expanded={noteExpanded}
                    onClick={() => setNoteExpanded((current) => !current)}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700/80 bg-[#141c2f]/80 px-3.5 py-2.5 text-sm font-medium text-slate-300 transition hover:border-slate-600 hover:text-white"
                  >
                    <MessageSquarePlus className="h-4 w-4" aria-hidden="true" />
                    {noteExpanded ? 'Hide note' : 'Add note'}
                  </button>
                ) : null}
              </div>

              {!isAdmin && !isAvailable && noteExpanded ? (
                <div className="max-w-xl">
                  <label htmlFor="request-note" className="mb-1.5 block text-xs font-medium text-slate-300">
                    Request note (optional)
                  </label>
                  <textarea
                    id="request-note"
                    rows={2}
                    value={note}
                    onChange={(event) => setNote(event.target.value)}
                    placeholder="Preferred edition, language, or note…"
                    className="w-full rounded-xl border border-slate-700 bg-[#0b0f19]/90 px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                  />
                </div>
              ) : null}
            </div>
          </div>
        </div>
      </section>

      <section className="rounded-2xl border border-slate-800/90 bg-[#141c2f]">
        <button
          type="button"
          aria-expanded={releasesExpanded}
          onClick={() => setReleasesExpanded((current) => !current)}
          className="flex w-full items-center justify-between gap-3 px-6 py-4 text-left transition hover:bg-slate-800/40"
        >
          <span className="text-base font-semibold text-white">Releases</span>
          {releasesExpanded ? (
            <ChevronUp className="h-5 w-5 text-slate-400" aria-hidden="true" />
          ) : (
            <ChevronDown className="h-5 w-5 text-slate-400" aria-hidden="true" />
          )}
        </button>

        {releasesExpanded ? (
          <div className="border-t border-slate-800/80 p-6">
            {releasesQuery.isLoading ? (
              <div className="flex items-center gap-2 text-sm text-slate-400">
                <Loader2 className="h-4 w-4 animate-spin text-sky-400" aria-hidden="true" />
                Searching available releases…
              </div>
            ) : releasesQuery.isError ? (
              <QueryErrorBanner
                error={releasesQuery.error}
                fallbackMessage="Unable to load available releases."
                onRetry={() => void releasesQuery.refetch()}
              />
            ) : releases.length === 0 ? (
              <p className="text-sm text-slate-400">No matching releases found.</p>
            ) : (
              <div className="space-y-2">
                {releases.map((release) => {
                  const selected = selectedReleaseId === release.id;
                  return (
                    <button
                      key={release.id}
                      type="button"
                      onClick={() => setSelectedReleaseId(selected ? '' : release.id)}
                      className={`flex w-full items-start justify-between gap-3 rounded-xl border p-3.5 text-left text-sm transition ${
                        selected
                          ? 'border-sky-400/70 bg-sky-500/15 text-white'
                          : 'border-slate-700/70 bg-[#0b0f19]/70 text-slate-200 hover:border-slate-600'
                      }`}
                    >
                      <div className="min-w-0">
                        <p className="truncate font-medium">{release.title}</p>
                        <div className="mt-1 flex flex-wrap gap-2 text-xs text-slate-400">
                          {release.format ? <span>{release.format}</span> : null}
                          {release.sizeLabel ? <span>{release.sizeLabel}</span> : null}
                          {release.indexer ? <span>{release.indexer}</span> : null}
                          {release.instanceName ? <span>{release.instanceName}</span> : null}
                        </div>
                      </div>
                      {selected ? (
                        <Check className="h-4 w-4 shrink-0 text-sky-300" aria-hidden="true" />
                      ) : null}
                    </button>
                  );
                })}
              </div>
            )}
          </div>
        ) : null}
      </section>

      <ImageLightbox
        open={lightboxOpen && !coverFailed}
        src={coverSrc}
        alt={detail.title}
        onClose={() => setLightboxOpen(false)}
      />
    </div>
  );
}
