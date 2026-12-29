import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  Ban,
  BookOpen,
  ChevronDown,
  ChevronUp,
  ExternalLink,
  Film,
  Flag,
  Headphones,
  Languages,
  Loader2,
  Maximize2,
  MessageSquarePlus,
  Send,
  ShieldCheck,
  SlidersHorizontal,
  Sparkles,
  Tv,
} from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { useLocation, useNavigate, useParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import { createIssue, ISSUE_TYPES, type IssueType } from '../../core/api/issues';
import { addBlocklistItem, removeBlocklistItem } from '../../core/api/parity';
import {
  MEDIA_DOMAINS,
  mediaDomainLabel,
  mediaItemKey,
  safeCoverUrl,
  safeExternalUrl,
  type MediaDetail,
  type MediaDomain,
  type MediaItem,
  type MonitorType,
  type RequestOptionsResponse,
  type UserProfile,
} from '../../core/api/types';
import { AvailabilityBadge, Badge } from '../../core/ui/Badge';
import { ImageLightbox } from '../../core/ui/ImageLightbox';
import { ModalDialog } from '../../core/ui/ModalDialog';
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

  const [needsTranslation, setNeedsTranslation] = useState(false);
  const [monitorType, setMonitorType] = useState<MonitorType>('all');
  const [selectedSeasons, setSelectedSeasons] = useState<number[]>([]);
  const [note, setNote] = useState('');
  const [noteExpanded, setNoteExpanded] = useState(false);
  const [advancedOpen, setAdvancedOpen] = useState(false);
  const [targetInstanceId, setTargetInstanceId] = useState('');
  const [rootFolderOverride, setRootFolderOverride] = useState('');
  const [qualityProfileOverride, setQualityProfileOverride] = useState('');
  const [tagsOverride, setTagsOverride] = useState('');
  const [requestedByUserId, setRequestedByUserId] = useState('');
  const [lightboxOpen, setLightboxOpen] = useState(false);
  const [coverFailed, setCoverFailed] = useState(false);
  const [issueModalOpen, setIssueModalOpen] = useState(false);
  const [issueType, setIssueType] = useState<IssueType>('video');
  const [problemSeason, setProblemSeason] = useState('');
  const [problemEpisode, setProblemEpisode] = useState('');
  const [issueMessage, setIssueMessage] = useState('');
  const activeKeyRef = useRef(currentKey);
  const initializedSeasonsKeyRef = useRef('');

  useEffect(() => {
    activeKeyRef.current = currentKey;
    initializedSeasonsKeyRef.current = '';
    setNeedsTranslation(false);
    setMonitorType('all');
    setSelectedSeasons([]);
    setNote('');
    setNoteExpanded(false);
    setAdvancedOpen(false);
    setTargetInstanceId('');
    setRootFolderOverride('');
    setQualityProfileOverride('');
    setTagsOverride('');
    setRequestedByUserId('');
    setLightboxOpen(false);
    setCoverFailed(false);
    setIssueModalOpen(false);
    setIssueType('video');
    setProblemSeason('');
    setProblemEpisode('');
    setIssueMessage('');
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

  useEffect(() => {
    if (!detailQuery.data || initializedSeasonsKeyRef.current === currentKey) {
      return;
    }
    initializedSeasonsKeyRef.current = currentKey;
    const seasons = detailQuery.data.seasons ?? [];
    if (detailQuery.data.availabilityStatus === 'partially_available' && seasons.length > 0) {
      const missingRegular = seasons
        .filter(
          (season) =>
            season.seasonNumber > 0 &&
            season.availabilityStatus !== 'available' &&
            season.availabilityStatus !== 'requested' &&
            season.availabilityStatus !== 'pending',
        )
        .map((season) => season.seasonNumber);
      setMonitorType('specific_seasons');
      setSelectedSeasons(missingRegular);
    }
  }, [currentKey, detailQuery.data]);

  const detailIsAdult = Boolean(detail?.isAdult);
  const detailAvailable = detail?.availabilityStatus === 'available';
  const detailIsBlocklisted =
    Boolean(detail?.isBlocklisted) || detail?.availabilityStatus === 'blocklisted';
  const isEpisodic = detail?.mediaType === 'tv' || detail?.mediaType === 'anime';
  const detailSeasons = detail?.seasons ?? [];

  const requestOptionsQuery = useQuery({
    queryKey: ['request-options', parsedMediaType, detailIsAdult],
    enabled: hasValidRoute && detail !== null && !detailAvailable && !detailIsBlocklisted,
    retry: false,
    queryFn: () =>
      apiFetch<RequestOptionsResponse>(
        `/api/v1/requests/options?mediaType=${encodeURIComponent(parsedMediaType!)}&isAdult=${detailIsAdult ? 'true' : 'false'}`,
      ),
  });

  const adminUsersQuery = useQuery({
    queryKey: ['admin-users'],
    enabled: isAdmin && hasValidRoute && detail !== null && !detailAvailable && !detailIsBlocklisted,
    retry: false,
    queryFn: () => apiFetch<{ items?: UserProfile[] }>('/api/v1/users'),
  });

  const translationMutation = useMutation({
    mutationFn: (snapshot: MediaDetail) => {
      const payload: Record<string, unknown> = {
        mediaType: snapshot.mediaType,
        providerId: snapshot.providerId,
        externalId: snapshot.externalId,
        title: snapshot.title,
        isAdult: snapshot.isAdult ?? false,
      };
      if (snapshot.canonicalUrl) {
        payload.sourceUrl = snapshot.canonicalUrl;
      }
      if (snapshot.genres && snapshot.genres.length > 0) {
        payload.genres = snapshot.genres;
      }
      if (snapshot.language) {
        payload.languages = [snapshot.language];
      }
      if (snapshot.externalIds && Object.keys(snapshot.externalIds).length > 0) {
        payload.externalIds = snapshot.externalIds;
      }
      return apiFetch('/api/v1/requests/translate', {
        method: 'POST',
        body: JSON.stringify(payload),
      });
    },
    onSuccess: async (_data, snapshot) => {
      pushToast(`Translation requested for "${snapshot.title}"`, 'success');
      await queryClient.invalidateQueries({ queryKey: ['requests'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to request translation.',
        'error',
      );
    },
  });

  const requestMutation = useMutation({
    mutationFn: ({
      snapshot,
      translate,
      submittedNote,
      is4k,
    }: {
      submittedKey: string;
      snapshot: MediaDetail;
      translate: boolean;
      submittedNote: string;
      is4k: boolean;
    }) => {
      const payload: Record<string, unknown> = {
        mediaType: snapshot.mediaType,
        providerId: snapshot.providerId,
        externalId: snapshot.externalId,
        title: snapshot.title,
        coverUrl: snapshot.coverUrl,
        isAdult: snapshot.isAdult ?? false,
        sourceUrl: snapshot.canonicalUrl || undefined,
        translate,
        is4k,
        note: submittedNote || undefined,
      };
      if (snapshot.genres && snapshot.genres.length > 0) {
        payload.genres = snapshot.genres;
      }
      if (snapshot.language) {
        payload.languages = [snapshot.language];
      }
      if (snapshot.externalIds && Object.keys(snapshot.externalIds).length > 0) {
        payload.externalIds = snapshot.externalIds;
      }
      if (snapshot.mediaType === 'tv' || snapshot.mediaType === 'anime') {
        payload.monitorType = monitorType;
        if (monitorType === 'specific_seasons') {
          payload.seasons = [...new Set(selectedSeasons)].sort((a, b) => a - b);
        }
      }
      if (isAdmin) {
        const trimmedTarget = targetInstanceId.trim();
        const trimmedRoot = rootFolderOverride.trim();
        const trimmedProfile = qualityProfileOverride.trim();
        const parsedTags = tagsOverride
          .split(',')
          .map((entry) => entry.trim())
          .filter((entry) => entry.length > 0);
        if (trimmedTarget.length > 0) {
          payload.targetInstanceId = trimmedTarget;
        }
        if (trimmedRoot.length > 0) {
          payload.rootFolderPath = trimmedRoot;
        }
        if (trimmedProfile.length > 0) {
          payload.qualityProfileId = /^\d+$/.test(trimmedProfile)
            ? Number.parseInt(trimmedProfile, 10)
            : trimmedProfile;
        }
        if (parsedTags.length > 0) {
          payload.tags = parsedTags;
        }
        if (requestedByUserId.trim().length > 0) {
          payload.requestedByUserId = /^\d+$/.test(requestedByUserId.trim())
            ? Number.parseInt(requestedByUserId.trim(), 10)
            : requestedByUserId.trim();
        }
      }
      return apiFetch('/api/v1/requests', {
        method: 'POST',
        body: JSON.stringify(payload),
      });
    },
    onSuccess: async (_data, variables) => {
      pushToast(
        variables.is4k
          ? `Requested 4K "${variables.snapshot.title}"`
          : `Requested "${variables.snapshot.title}"`,
        'success',
      );
      if (activeKeyRef.current === variables.submittedKey) {
        setNote('');
        setNoteExpanded(false);
        setNeedsTranslation(false);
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

  const blocklistMutation = useMutation({
    mutationFn: async ({
      snapshot,
      currentlyBlocklisted,
    }: {
      snapshot: MediaDetail;
      currentlyBlocklisted: boolean;
    }) => {
      if (currentlyBlocklisted) {
        await removeBlocklistItem({
          mediaType: snapshot.mediaType,
          providerId: snapshot.providerId,
          externalId: snapshot.externalId,
        });
        return;
      }
      await addBlocklistItem({
        mediaType: snapshot.mediaType,
        providerId: snapshot.providerId,
        externalId: snapshot.externalId,
        title: snapshot.title,
        isAdult: snapshot.isAdult ?? false,
      });
    },
    onSuccess: async (_data, variables) => {
      pushToast(
        variables.currentlyBlocklisted
          ? `Removed "${variables.snapshot.title}" from blocklist`
          : `Blocklisted "${variables.snapshot.title}"`,
        'success',
      );
      await Promise.all([
        queryClient.invalidateQueries({ queryKey: ['media-detail'] }),
        queryClient.invalidateQueries({ queryKey: ['discover'] }),
        queryClient.invalidateQueries({ queryKey: ['catalog-browse'] }),
        queryClient.invalidateQueries({ queryKey: ['search'] }),
        queryClient.invalidateQueries({ queryKey: ['admin-blocklist'] }),
      ]);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to update blocklist.',
        'error',
      );
    },
  });

  const issueMutation = useMutation({
    mutationFn: ({
      snapshot,
      selectedType,
      seasonRaw,
      episodeRaw,
      message,
    }: {
      snapshot: MediaDetail;
      selectedType: IssueType;
      seasonRaw: string;
      episodeRaw: string;
      message: string;
    }) => {
      const parsedSeason = seasonRaw.trim() ? Number.parseInt(seasonRaw.trim(), 10) : undefined;
      const parsedEpisode = episodeRaw.trim() ? Number.parseInt(episodeRaw.trim(), 10) : undefined;
      return createIssue({
        mediaType: snapshot.mediaType,
        providerId: snapshot.providerId,
        externalId: snapshot.externalId,
        title: snapshot.title,
        isAdult: snapshot.isAdult ?? false,
        issueType: selectedType,
        ...(parsedSeason && parsedSeason > 0 ? { problemSeason: parsedSeason } : {}),
        ...(parsedEpisode && parsedEpisode > 0 ? { problemEpisode: parsedEpisode } : {}),
        message: message.trim(),
      });
    },
    onSuccess: async (_data, variables) => {
      pushToast(`Issue reported for "${variables.snapshot.title}"`, 'success');
      setIssueModalOpen(false);
      setIssueType('video');
      setProblemSeason('');
      setProblemEpisode('');
      setIssueMessage('');
      await queryClient.invalidateQueries({ queryKey: ['issues'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to report issue.',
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
  const isBlocklisted =
    Boolean(detail.isBlocklisted) || detail.availabilityStatus === 'blocklisted';
  const canRequest = !isAvailable && !isBlocklisted;
  const requestDisabled =
    requestMutation.isPending ||
    (isEpisodic && monitorType === 'specific_seasons' && selectedSeasons.length === 0);
  const canRequestTranslation =
    isAvailable || detail.availabilityStatus === 'partially_available';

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
                {isBlocklisted && detail.availabilityStatus !== 'blocklisted' ? (
                  <Badge tone="rose">Blocklisted</Badge>
                ) : null}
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

              {isEpisodic && canRequest ? (
                <div className="space-y-3 rounded-2xl border border-slate-800 bg-[#0b0f19]/80 p-4">
                  <div className="flex flex-wrap items-center justify-between gap-3">
                    <div className="flex items-center gap-2">
                      <label
                        htmlFor="monitor-type-select"
                        className="text-xs font-medium text-slate-300"
                      >
                        Monitor
                      </label>
                      <select
                        id="monitor-type-select"
                        value={monitorType}
                        onChange={(event) => {
                          const next = event.target.value as MonitorType;
                          setMonitorType(next);
                          if (next === 'specific_seasons' && selectedSeasons.length === 0) {
                            setSelectedSeasons(
                              detailSeasons
                                .filter(
                                  (season) =>
                                    season.seasonNumber > 0 &&
                                    season.availabilityStatus !== 'available' &&
                                    season.availabilityStatus !== 'requested' &&
                                    season.availabilityStatus !== 'pending',
                                )
                                .map((season) => season.seasonNumber),
                            );
                          }
                        }}
                        className="rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-1.5 text-xs font-medium text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                      >
                        <option value="all">All</option>
                        <option value="future">Future only</option>
                        <option value="missing_and_future">Missing &amp; future</option>
                        <option value="specific_seasons">Specific seasons</option>
                      </select>
                    </div>

                    {detailSeasons.length > 0 ? (
                      <div className="flex items-center gap-2">
                        <button
                          type="button"
                          onClick={() => {
                            setMonitorType('specific_seasons');
                            setSelectedSeasons(
                              detailSeasons
                                .filter(
                                  (season) =>
                                    season.seasonNumber > 0 &&
                                    season.availabilityStatus !== 'available' &&
                                    season.availabilityStatus !== 'requested' &&
                                    season.availabilityStatus !== 'pending',
                                )
                                .map((season) => season.seasonNumber),
                            );
                          }}
                          className="rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:border-slate-500 hover:text-white"
                        >
                          Select missing
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            setMonitorType('specific_seasons');
                            setSelectedSeasons(
                              detailSeasons
                                .filter((season) => season.seasonNumber > 0)
                                .map((season) => season.seasonNumber),
                            );
                          }}
                          className="rounded-lg border border-slate-700 bg-[#141c2f] px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:border-slate-500 hover:text-white"
                        >
                          Select all
                        </button>
                      </div>
                    ) : null}
                  </div>

                  {detailSeasons.length > 0 ? (
                    <div className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
                      {detailSeasons.map((season) => {
                        const checked =
                          monitorType === 'specific_seasons' &&
                          selectedSeasons.includes(season.seasonNumber);
                        const isSpecial = season.seasonNumber === 0;
                        return (
                          <label
                            key={season.seasonNumber}
                            className={`flex cursor-pointer items-center justify-between gap-2 rounded-xl border px-3 py-2 text-xs transition ${
                              checked
                                ? 'border-sky-500/60 bg-sky-500/10 text-white'
                                : 'border-slate-800 bg-[#141c2f]/70 text-slate-300 hover:border-slate-600'
                            }`}
                          >
                            <span className="flex min-w-0 items-center gap-2">
                              <input
                                type="checkbox"
                                checked={checked}
                                onChange={(event) => {
                                  const nextChecked = event.target.checked;
                                  setMonitorType('specific_seasons');
                                  setSelectedSeasons((current) =>
                                    nextChecked
                                      ? [...new Set([...current, season.seasonNumber])].sort(
                                          (a, b) => a - b,
                                        )
                                      : current.filter((n) => n !== season.seasonNumber),
                                  );
                                }}
                                className="h-3.5 w-3.5 rounded border-slate-600 bg-[#0b0f19] accent-sky-500"
                              />
                              <span className="truncate font-medium">
                                {isSpecial ? `${season.name} (opt-in)` : season.name}
                              </span>
                            </span>
                            <span className="flex shrink-0 items-center gap-1.5">
                              <span className="text-[11px] text-slate-400">
                                {season.episodeCount} ep
                              </span>
                              <AvailabilityBadge status={season.availabilityStatus} />
                            </span>
                          </label>
                        );
                      })}
                    </div>
                  ) : null}
                </div>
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

                {canRequestTranslation ? (
                  <button
                    type="button"
                    disabled={translationMutation.isPending}
                    onClick={() => translationMutation.mutate(detail)}
                    className="inline-flex items-center gap-2 rounded-xl border border-amber-500/40 bg-amber-500/15 px-4 py-2.5 text-sm font-semibold text-amber-100 transition hover:bg-amber-500/25 disabled:opacity-60"
                  >
                    {translationMutation.isPending ? (
                      <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
                    ) : (
                      <Languages className="h-4 w-4" aria-hidden="true" />
                    )}
                    Request Translation (KeigoSub)
                  </button>
                ) : null}

                {canRequestTranslation ? (
                  <button
                    type="button"
                    onClick={() => setIssueModalOpen(true)}
                    className="inline-flex items-center gap-2 rounded-xl border border-rose-500/40 bg-rose-500/15 px-4 py-2.5 text-sm font-semibold text-rose-100 transition hover:bg-rose-500/25"
                  >
                    <Flag className="h-4 w-4" aria-hidden="true" />
                    Report Issue
                  </button>
                ) : null}

                {canRequest ? (
                  <button
                    type="button"
                    disabled={requestDisabled}
                    onClick={() =>
                      requestMutation.mutate({
                        submittedKey: currentKey,
                        snapshot: detail,
                        translate: needsTranslation,
                        submittedNote: isAdmin ? '' : note.trim(),
                        is4k: false,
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

                {canRequest && requestOptionsQuery.data?.has4k ? (
                  <button
                    type="button"
                    disabled={requestDisabled}
                    onClick={() =>
                      requestMutation.mutate({
                        submittedKey: currentKey,
                        snapshot: detail,
                        translate: needsTranslation,
                        submittedNote: isAdmin ? '' : note.trim(),
                        is4k: true,
                      })
                    }
                    className="inline-flex items-center gap-2 rounded-xl border border-sky-400/50 bg-sky-500/15 px-4 py-2.5 text-sm font-semibold text-sky-100 transition hover:bg-sky-500/25 disabled:opacity-60"
                  >
                    <Send className="h-4 w-4" aria-hidden="true" />
                    Request 4K
                  </button>
                ) : null}

                {canRequest ? (
                  <label className="inline-flex cursor-pointer items-center gap-2 rounded-xl border border-slate-700/80 bg-[#141c2f]/80 px-3.5 py-2.5 text-sm font-medium text-slate-200 transition hover:border-slate-600">
                    <input
                      type="checkbox"
                      checked={needsTranslation}
                      onChange={(event) => setNeedsTranslation(event.target.checked)}
                      className="h-4 w-4 rounded border-slate-600 bg-[#0b0f19] accent-sky-500"
                    />
                    Needs translation (KeigoSub)
                  </label>
                ) : null}

                {isAdmin && canRequest ? (
                  <button
                    type="button"
                    aria-expanded={advancedOpen}
                    onClick={() => setAdvancedOpen((current) => !current)}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700/80 bg-[#141c2f]/80 px-3.5 py-2.5 text-sm font-medium text-slate-300 transition hover:border-slate-600 hover:text-white"
                  >
                    <SlidersHorizontal className="h-4 w-4" aria-hidden="true" />
                    Advanced Options
                    {advancedOpen ? (
                      <ChevronUp className="h-3.5 w-3.5" aria-hidden="true" />
                    ) : (
                      <ChevronDown className="h-3.5 w-3.5" aria-hidden="true" />
                    )}
                  </button>
                ) : null}

                {!isAdmin && canRequest ? (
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

                {isAdmin ? (
                  <button
                    type="button"
                    disabled={blocklistMutation.isPending}
                    onClick={() =>
                      blocklistMutation.mutate({
                        snapshot: detail,
                        currentlyBlocklisted: isBlocklisted,
                      })
                    }
                    className={`inline-flex items-center gap-1.5 rounded-xl border px-3.5 py-2.5 text-sm font-medium transition disabled:opacity-60 ${
                      isBlocklisted
                        ? 'border-emerald-500/40 bg-emerald-500/15 text-emerald-100 hover:bg-emerald-500/25'
                        : 'border-rose-500/40 bg-rose-500/15 text-rose-100 hover:bg-rose-500/25'
                    }`}
                  >
                    {blocklistMutation.isPending ? (
                      <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
                    ) : isBlocklisted ? (
                      <ShieldCheck className="h-4 w-4" aria-hidden="true" />
                    ) : (
                      <Ban className="h-4 w-4" aria-hidden="true" />
                    )}
                    {isBlocklisted ? 'Unblock' : 'Blocklist'}
                  </button>
                ) : null}
              </div>

              {isAdmin && canRequest && advancedOpen ? (
                <div className="grid max-w-2xl gap-3 rounded-2xl border border-slate-800 bg-[#0b0f19]/80 p-4 sm:grid-cols-2">
                  <div>
                    <label
                      htmlFor="adv-target-instance"
                      className="mb-1 block text-xs font-medium text-slate-300"
                    >
                      Target Instance
                    </label>
                    <select
                      id="adv-target-instance"
                      value={targetInstanceId}
                      onChange={(event) => setTargetInstanceId(event.target.value)}
                      className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    >
                      <option value="">Automatic default</option>
                      {(requestOptionsQuery.data?.items ?? []).map((instance) => (
                        <option key={instance.id} value={instance.id}>
                          {instance.name} ({instance.kind}{instance.is4k ? ', 4K' : ''})
                        </option>
                      ))}
                    </select>
                  </div>

                  <div>
                    <label
                      htmlFor="adv-root-folder"
                      className="mb-1 block text-xs font-medium text-slate-300"
                    >
                      Root Folder Override
                    </label>
                    <input
                      id="adv-root-folder"
                      value={rootFolderOverride}
                      onChange={(event) => setRootFolderOverride(event.target.value)}
                      placeholder="/movies/custom"
                      className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    />
                  </div>

                  <div>
                    <label
                      htmlFor="adv-quality-profile"
                      className="mb-1 block text-xs font-medium text-slate-300"
                    >
                      Quality Profile ID
                    </label>
                    <input
                      id="adv-quality-profile"
                      value={qualityProfileOverride}
                      onChange={(event) => setQualityProfileOverride(event.target.value)}
                      placeholder="Default profile"
                      className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    />
                  </div>

                  <div>
                    <label
                      htmlFor="adv-tags"
                      className="mb-1 block text-xs font-medium text-slate-300"
                    >
                      Tags
                    </label>
                    <input
                      id="adv-tags"
                      value={tagsOverride}
                      onChange={(event) => setTagsOverride(event.target.value)}
                      placeholder="vip, remux"
                      className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    />
                  </div>

                  <div className="sm:col-span-2">
                    <label
                      htmlFor="adv-requested-by"
                      className="mb-1 block text-xs font-medium text-slate-300"
                    >
                      Request on behalf of
                    </label>
                    <select
                      id="adv-requested-by"
                      value={requestedByUserId}
                      onChange={(event) => setRequestedByUserId(event.target.value)}
                      className="w-full rounded-xl border border-slate-700 bg-[#141c2f] px-3 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                    >
                      <option value="">Myself ({auth.user?.username ?? 'admin'})</option>
                      {(Array.isArray(adminUsersQuery.data?.items)
                        ? adminUsersQuery.data.items
                        : []
                      )
                        .filter((user) => user.enabled && user.id !== auth.user?.id)
                        .map((user) => (
                          <option key={user.id} value={user.id}>
                            {user.displayName ? `${user.displayName} (${user.username})` : user.username}
                          </option>
                        ))}
                    </select>
                  </div>
                </div>
              ) : null}

              {!isAdmin && canRequest && noteExpanded ? (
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

      <ImageLightbox
        open={lightboxOpen && !coverFailed}
        src={coverSrc}
        alt={detail.title}
        onClose={() => setLightboxOpen(false)}
      />

      <ModalDialog
        open={issueModalOpen}
        title="Report Issue"
        subtitle={detail.title}
        maxWidthClass="max-w-lg"
        onClose={() => {
          if (!issueMutation.isPending) {
            setIssueModalOpen(false);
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
            issueMutation.mutate({
              snapshot: detail,
              selectedType: issueType,
              seasonRaw: problemSeason,
              episodeRaw: problemEpisode,
              message: issueMessage,
            });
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
              onClick={() => setIssueModalOpen(false)}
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
      </ModalDialog>
    </div>
  );
}
