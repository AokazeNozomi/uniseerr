import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { useToast } from '@uniseerr/arr-ui/primitives';
import { ArrowLeft } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { useLocation, useNavigate, useParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { addBlocklistItem, removeBlocklistItem } from '../../core/api/blocklist';
import { getMediaDetail } from '../../core/api/catalog';
import { ApiError } from '../../core/api/client';
import {
  invalidateBlocklistMutation,
  invalidateRequestMutation,
} from '../../core/api/invalidate';
import { queryKeys } from '../../core/api/queryKeys';
import {
  createRequest,
  getRequestOptions,
  requestMediaTranslation,
} from '../../core/api/requests';
import {
  MEDIA_DOMAINS,
  mediaItemKey,
  safeExternalUrl,
  type MediaDetail,
  type MediaDomain,
  type MediaItem,
  type MonitorType,
} from '../../core/api/types';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import {
  AdminRequestOverridesPanel,
  type AdminRequestOverrides,
} from './AdminRequestOverridesPanel';
import { MediaActionBar } from './MediaActionBar';
import { MediaHeroHeader } from './MediaHeroHeader';
import { ReportIssueModal } from './ReportIssueModal';
import { SeasonMonitorPicker, selectMissingSeasons } from './SeasonMonitorPicker';

function parseMediaDomain(raw: string | undefined): MediaDomain | null {
  if (!raw) {
    return null;
  }
  const normalized = raw.trim().toLowerCase();
  return MEDIA_DOMAINS.find((entry) => entry.value === normalized)?.value ?? null;
}

const EMPTY_OVERRIDES: AdminRequestOverrides = {
  targetInstanceId: '',
  rootFolderOverride: '',
  qualityProfileOverride: '',
  tagsOverride: '',
  requestedByUserId: '',
};

function MediaDetailView({
  mediaType,
  providerId,
  externalId,
  seedItem,
}: {
  mediaType: MediaDomain;
  providerId: string;
  externalId: string;
  seedItem?: MediaItem;
}) {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [needsTranslation, setNeedsTranslation] = useState(false);
  const [monitorType, setMonitorType] = useState<MonitorType>('all');
  const [selectedSeasons, setSelectedSeasons] = useState<number[]>([]);
  const [note, setNote] = useState('');
  const [noteExpanded, setNoteExpanded] = useState(false);
  const [advancedOpen, setAdvancedOpen] = useState(false);
  const [overrides, setOverrides] = useState<AdminRequestOverrides>(EMPTY_OVERRIDES);
  const [issueModalOpen, setIssueModalOpen] = useState(false);
  const initializedSeasonsRef = useRef(false);

  const detailQuery = useQuery({
    queryKey: queryKeys.mediaDetail(mediaType, providerId, externalId),
    queryFn: ({ signal }) => getMediaDetail(mediaType, providerId, externalId, signal),
  });

  const detail: MediaDetail | null = detailQuery.data
    ? { ...seedItem, ...detailQuery.data }
    : seedItem
      ? { ...seedItem }
      : null;

  useEffect(() => {
    if (!detailQuery.data || initializedSeasonsRef.current) {
      return;
    }
    initializedSeasonsRef.current = true;
    const seasons = detailQuery.data.seasons ?? [];
    if (detailQuery.data.availabilityStatus === 'partially_available' && seasons.length > 0) {
      setMonitorType('specific_seasons');
      setSelectedSeasons(selectMissingSeasons(seasons));
    }
  }, [detailQuery.data]);

  const detailIsAdult = Boolean(detail?.isAdult);
  const detailAvailable = detail?.availabilityStatus === 'available';
  const detailIsBlocklisted =
    Boolean(detail?.isBlocklisted) || detail?.availabilityStatus === 'blocklisted';
  const isEpisodic = detail?.mediaType === 'tv' || detail?.mediaType === 'anime';
  const detailSeasons = detail?.seasons ?? [];

  const requestOptionsQuery = useQuery({
    queryKey: queryKeys.requestOptions(mediaType, detailIsAdult),
    enabled: detail !== null && !detailAvailable && !detailIsBlocklisted,
    retry: false,
    queryFn: ({ signal }) => getRequestOptions(mediaType, detailIsAdult, signal),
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
      return requestMediaTranslation(payload);
    },
    onSuccess: async (_data, snapshot) => {
      pushToast(`Translation requested for "${snapshot.title}"`, 'success');
      await invalidateRequestMutation(queryClient);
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
        const trimmedTarget = overrides.targetInstanceId.trim();
        const trimmedRoot = overrides.rootFolderOverride.trim();
        const trimmedProfile = overrides.qualityProfileOverride.trim();
        const parsedTags = overrides.tagsOverride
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
        const trimmedUserId = overrides.requestedByUserId.trim();
        if (trimmedUserId.length > 0) {
          payload.requestedByUserId = /^\d+$/.test(trimmedUserId)
            ? Number.parseInt(trimmedUserId, 10)
            : trimmedUserId;
        }
      }
      return createRequest(payload);
    },
    onSuccess: async (_data, variables) => {
      pushToast(
        variables.is4k
          ? `Requested 4K "${variables.snapshot.title}"`
          : `Requested "${variables.snapshot.title}"`,
        'success',
      );
      setNote('');
      setNoteExpanded(false);
      setNeedsTranslation(false);
      await invalidateRequestMutation(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to submit request.', 'error');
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
      await invalidateBlocklistMutation(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to update blocklist.', 'error');
    },
  });

  function handleBack() {
    const historyIdx = (window.history.state as { idx?: number } | null)?.idx ?? 0;
    if (historyIdx > 0) {
      navigate(-1);
    } else {
      navigate('/');
    }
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
        ? [
            {
              label: 'Open in Media Server',
              service: 'media-server',
              url: fallbackPlaybackUrl,
              safeUrl: fallbackPlaybackUrl,
            },
          ]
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

      <MediaHeroHeader
        detail={detail}
        effectiveAllowAdult={auth.effectiveAllowAdult}
        isBlocklisted={isBlocklisted}
      >
        <div className="space-y-4">
          {detailQuery.isError ? (
            <QueryErrorBanner
              error={detailQuery.error}
              fallbackMessage="Unable to refresh title details."
              onRetry={() => void detailQuery.refetch()}
            />
          ) : null}

          {isEpisodic && canRequest ? (
            <SeasonMonitorPicker
              seasons={detailSeasons}
              monitorType={monitorType}
              selectedSeasons={selectedSeasons}
              onMonitorTypeChange={setMonitorType}
              onSelectedSeasonsChange={setSelectedSeasons}
            />
          ) : null}

          <MediaActionBar
            primaryServerLinks={primaryServerLinks}
            isAvailable={isAvailable}
            canRequestTranslation={canRequestTranslation}
            canRequest={canRequest}
            has4k={Boolean(requestOptionsQuery.data?.has4k)}
            isAdmin={isAdmin}
            isBlocklisted={isBlocklisted}
            requestDisabled={requestDisabled}
            requestPending={requestMutation.isPending}
            translationPending={translationMutation.isPending}
            blocklistPending={blocklistMutation.isPending}
            needsTranslation={needsTranslation}
            advancedOpen={advancedOpen}
            noteExpanded={noteExpanded}
            onRequestTranslation={() => translationMutation.mutate(detail)}
            onOpenReportIssue={() => setIssueModalOpen(true)}
            onRequest={(is4k) =>
              requestMutation.mutate({
                snapshot: detail,
                translate: needsTranslation,
                submittedNote: isAdmin ? '' : note.trim(),
                is4k,
              })
            }
            onToggleNeedsTranslation={setNeedsTranslation}
            onToggleAdvanced={() => setAdvancedOpen((current) => !current)}
            onToggleNote={() => setNoteExpanded((current) => !current)}
            onToggleBlocklist={() =>
              blocklistMutation.mutate({
                snapshot: detail,
                currentlyBlocklisted: isBlocklisted,
              })
            }
          />

          {isAdmin && canRequest && advancedOpen ? (
            <AdminRequestOverridesPanel
              currentUser={auth.user}
              options={requestOptionsQuery.data?.items ?? []}
              values={overrides}
              onChange={(patch) => setOverrides((current) => ({ ...current, ...patch }))}
            />
          ) : null}

          {!isAdmin && canRequest && noteExpanded ? (
            <div className="max-w-xl">
              <label
                htmlFor="request-note"
                className="mb-1.5 block text-xs font-medium text-slate-300"
              >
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
      </MediaHeroHeader>

      <ReportIssueModal
        open={issueModalOpen}
        detail={detail}
        isEpisodic={isEpisodic}
        onClose={() => setIssueModalOpen(false)}
      />
    </div>
  );
}

export function MediaDetailPage() {
  const navigate = useNavigate();
  const location = useLocation();
  const params = useParams<{ mediaType: string; providerId: string; externalId: string }>();

  const parsedMediaType = parseMediaDomain(params.mediaType);
  const providerId = params.providerId ?? '';
  const externalId = params.externalId ?? '';
  const hasValidRoute = Boolean(parsedMediaType && providerId && externalId);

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

  const currentKey = mediaItemKey({ mediaType: parsedMediaType!, providerId, externalId });
  const locationState = location.state as { item?: MediaItem } | null;
  const seedItem =
    locationState?.item && mediaItemKey(locationState.item) === currentKey
      ? locationState.item
      : undefined;

  return (
    <MediaDetailView
      key={currentKey}
      mediaType={parsedMediaType!}
      providerId={providerId}
      externalId={externalId}
      seedItem={seedItem}
    />
  );
}
