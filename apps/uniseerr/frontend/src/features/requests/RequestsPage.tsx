import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  AlertCircle,
  AlertTriangle,
  Ban,
  BookOpen,
  Check,
  Film,
  Headphones,
  Inbox,
  Languages,
  Pencil,
  RefreshCw,
  RotateCcw,
  Search,
  Send,
  Sparkles,
  Trash2,
  Tv,
  X,
} from 'lucide-react';
import { useEffect, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  mediaDomainLabel,
  safeCoverUrl,
  TERMINAL_REQUEST_STATUSES,
  type MediaDomain,
  type MediaRequest,
  type RequestStatus,
  type ServiceInstance,
  type ServiceInstanceKind,
} from '../../core/api/types';
import { useDebouncedValue } from '../../core/hooks/useDebouncedValue';
import { Badge, RequestStatusBadge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { SearchableSelect, type SearchableSelectOption } from '../../core/ui/SearchableSelect';
import { useToast } from '../../core/ui/ToastProvider';

type RequestFilterTab = 'all' | 'pending' | 'active' | 'available' | 'failed' | 'declined';

const STATUS_TABS: readonly { id: RequestFilterTab; label: string }[] = [
  { id: 'all', label: 'All' },
  { id: 'pending', label: 'Pending' },
  { id: 'active', label: 'Active' },
  { id: 'available', label: 'Available' },
  { id: 'failed', label: 'Failed' },
  { id: 'declined', label: 'Declined' },
];

const ACTIVE_STATUSES: ReadonlySet<RequestStatus> = new Set([
  'approved',
  'queued',
  'downloading',
  'processing',
]);

const ACQUISITION_MEDIA_TYPES: Readonly<Partial<Record<ServiceInstanceKind, readonly MediaDomain[]>>> = {
  radarr: ['movie'],
  sonarr: ['tv', 'anime'],
  whisparr: ['tv'],
  scryer: ['movie', 'tv', 'anime'],
  inkarr: ['manga'],
  phonarr: ['audio'],
};

const POLL_INTERVAL_MS = 3000;

function matchesFilterTab(status: RequestStatus, tab: RequestFilterTab): boolean {
  switch (tab) {
    case 'all':
      return true;
    case 'pending':
      return status === 'pending';
    case 'active':
      return ACTIVE_STATUSES.has(status);
    case 'available':
      return status === 'available';
    case 'failed':
      return status === 'failed';
    case 'declined':
      return status === 'declined';
  }
}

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

function DomainThumbFallback({ mediaType }: { mediaType: MediaDomain }) {
  switch (mediaType) {
    case 'movie':
      return <Film className="h-5 w-5 text-slate-500" aria-hidden="true" />;
    case 'tv':
      return <Tv className="h-5 w-5 text-slate-500" aria-hidden="true" />;
    case 'anime':
      return <Sparkles className="h-5 w-5 text-slate-500" aria-hidden="true" />;
    case 'manga':
      return <BookOpen className="h-5 w-5 text-slate-500" aria-hidden="true" />;
    case 'audio':
      return <Headphones className="h-5 w-5 text-slate-500" aria-hidden="true" />;
  }
}

function RequestThumbnail({ request }: { request: MediaRequest }) {
  const [imageFailed, setImageFailed] = useState(false);
  const coverSrc = safeCoverUrl(request);
  const detailPath = `/media/${encodeURIComponent(request.mediaType)}/${encodeURIComponent(request.providerId)}/${encodeURIComponent(request.externalId)}`;

  return (
    <Link
      to={detailPath}
      className="relative h-24 w-16 shrink-0 overflow-hidden rounded-xl border border-slate-800 bg-slate-900 transition hover:border-sky-400/60 focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400"
      aria-label={`View ${request.title}`}
    >
      {imageFailed ? (
        <div className="flex h-full w-full items-center justify-center bg-gradient-to-br from-slate-800/90 to-[#0b0f19]">
          <DomainThumbFallback mediaType={request.mediaType} />
        </div>
      ) : (
        <img
          src={coverSrc}
          alt={request.title}
          loading="lazy"
          onError={() => setImageFailed(true)}
          className="h-full w-full object-cover"
        />
      )}
    </Link>
  );
}

type EditableMediaRequest = MediaRequest & {
  targetInstanceId?: string;
  rootFolderPath?: string;
  qualityProfileId?: string | number;
  libraryId?: string;
  tags?: string[];
};

export function RequestsPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const [statusTab, setStatusTab] = useState<RequestFilterTab>('all');
  const [searchInput, setSearchInput] = useState('');
  const debouncedSearch = useDebouncedValue(searchInput, 150);
  const [targetSelections, setTargetSelections] = useState<Record<string, string>>({});
  const [editingRequest, setEditingRequest] = useState<EditableMediaRequest | null>(null);
  const [editTargetInstanceId, setEditTargetInstanceId] = useState('');
  const [editQualityProfileId, setEditQualityProfileId] = useState('');
  const [editRootFolderPath, setEditRootFolderPath] = useState('');
  const [editTags, setEditTags] = useState('');
  const [editTranslate, setEditTranslate] = useState(false);
  const [editNote, setEditNote] = useState('');
  const [deletingRequest, setDeletingRequest] = useState<MediaRequest | null>(null);
  const [pageVisible, setPageVisible] = useState(
    () => typeof document === 'undefined' || document.visibilityState === 'visible',
  );

  useEffect(() => {
    function handleVisibilityChange() {
      setPageVisible(document.visibilityState === 'visible');
    }
    document.addEventListener('visibilitychange', handleVisibilityChange);
    return () => document.removeEventListener('visibilitychange', handleVisibilityChange);
  }, []);

  const requestsQuery = useQuery({
    queryKey: ['requests'],
    queryFn: () => apiFetch<{ items: MediaRequest[] }>('/api/v1/requests'),
    refetchInterval: (query) => {
      if (!pageVisible) {
        return false;
      }
      const items = query.state.data?.items;
      if (!Array.isArray(items)) {
        return false;
      }
      return items.some((entry) => !TERMINAL_REQUEST_STATUSES.has(entry.status))
        ? POLL_INTERVAL_MS
        : false;
    },
  });

  const instancesQuery = useQuery({
    queryKey: ['admin-instances'],
    enabled: isAdmin,
    retry: false,
    queryFn: () => apiFetch<{ items?: ServiceInstance[] }>('/api/v1/instances'),
  });

  const actionMutation = useMutation({
    mutationFn: ({
      id,
      action,
      targetInstanceId,
    }: {
      id: string;
      action: 'approve' | 'decline' | 'cancel' | 'dispatch';
      targetInstanceId?: string;
    }) =>
      apiFetch(`/api/v1/requests/${encodeURIComponent(id)}/${action}`, {
        method: 'POST',
        body:
          (action === 'approve' || action === 'dispatch') && targetInstanceId
            ? JSON.stringify({ targetInstanceId })
            : undefined,
      }),
    onSuccess: async (_data, variables) => {
      const label =
        variables.action === 'approve'
          ? 'approved'
          : variables.action === 'decline'
            ? 'declined'
            : variables.action === 'dispatch'
              ? 'dispatched'
              : 'cancelled';
      pushToast(`Request ${label}`, 'success');
      if (variables.action === 'approve' || variables.action === 'dispatch') {
        setTargetSelections((previous) => {
          if (!(variables.id in previous)) {
            return previous;
          }
          const next = { ...previous };
          delete next[variables.id];
          return next;
        });
      }
      await queryClient.invalidateQueries({ queryKey: ['requests'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Request action failed.',
        'error',
      );
    },
  });

  const retryMutation = useMutation({
    mutationFn: (request: MediaRequest) => {
      const payload: Record<string, unknown> = {
        mediaType: request.mediaType,
        providerId: request.providerId,
        externalId: request.externalId,
        title: request.title,
        isAdult: Boolean(request.isAdult),
      };
      if (request.coverUrl) {
        payload.coverUrl = request.coverUrl;
      }
      if (request.sourceUrl) {
        payload.sourceUrl = request.sourceUrl;
      }
      payload.translate = Boolean(request.translate);
      if (typeof request.is4k === 'boolean') {
        payload.is4k = request.is4k;
      }
      if (request.monitorType) {
        payload.monitorType = request.monitorType;
      }
      if (Array.isArray(request.seasons) && request.seasons.length > 0) {
        payload.seasons = request.seasons;
      }
      if (request.note) {
        payload.note = request.note;
      }
      return apiFetch<MediaRequest>('/api/v1/requests', {
        method: 'POST',
        body: JSON.stringify(payload),
      });
    },
    onSuccess: async () => {
      pushToast('Request submitted again', 'success');
      await queryClient.invalidateQueries({ queryKey: ['requests'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to submit request again.',
        'error',
      );
    },
  });

  const translateMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch<MediaRequest>(`/api/v1/requests/${encodeURIComponent(id)}/translate`, {
        method: 'POST',
      }),
    onSuccess: async () => {
      pushToast('Translation requested', 'success');
      await queryClient.invalidateQueries({ queryKey: ['requests'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to request translation.',
        'error',
      );
    },
  });

  const editMutation = useMutation({
    mutationFn: ({ id, payload }: { id: string; payload: Record<string, unknown> }) =>
      apiFetch<MediaRequest>(`/api/v1/requests/${encodeURIComponent(id)}`, {
        method: 'PATCH',
        body: JSON.stringify(payload),
      }),
    onSuccess: async () => {
      pushToast('Request updated', 'success');
      setEditingRequest(null);
      await queryClient.invalidateQueries({ queryKey: ['requests'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to update request.',
        'error',
      );
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) =>
      apiFetch(`/api/v1/requests/${encodeURIComponent(id)}`, {
        method: 'DELETE',
      }),
    onSuccess: async () => {
      pushToast('Request deleted', 'success');
      setDeletingRequest(null);
      await queryClient.invalidateQueries({ queryKey: ['requests'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to delete request.',
        'error',
      );
    },
  });

  function openEditModal(request: EditableMediaRequest) {
    setEditingRequest(request);
    setEditTargetInstanceId(request.targetInstanceId ?? '');
    setEditQualityProfileId(
      request.qualityProfileId !== undefined ? String(request.qualityProfileId) : '',
    );
    setEditRootFolderPath(request.rootFolderPath ?? '');
    setEditTags(Array.isArray(request.tags) ? request.tags.join(', ') : '');
    setEditTranslate(Boolean(request.translate));
    setEditNote(request.note ?? '');
  }

  function handleSaveEdit(event: React.FormEvent) {
    event.preventDefault();
    if (!editingRequest) {
      return;
    }
    const trimmedTarget = editTargetInstanceId.trim();
    const trimmedProfile = editQualityProfileId.trim();
    const trimmedRoot = editRootFolderPath.trim();
    const parsedTags = editTags
      .split(',')
      .map((entry) => entry.trim())
      .filter((entry) => entry.length > 0);
    const trimmedNote = editNote.trim();
    editMutation.mutate({
      id: editingRequest.id,
      payload: {
        targetInstanceId: trimmedTarget.length > 0 ? trimmedTarget : null,
        qualityProfileId:
          trimmedProfile.length === 0
            ? null
            : /^\d+$/.test(trimmedProfile)
              ? Number.parseInt(trimmedProfile, 10)
              : trimmedProfile,
        rootFolderPath: trimmedRoot.length > 0 ? trimmedRoot : null,
        tags: parsedTags,
        translate: editTranslate,
        note: trimmedNote.length > 0 ? trimmedNote : null,
      },
    });
  }

  const requests = useMemo(
    () => (Array.isArray(requestsQuery.data?.items) ? requestsQuery.data.items : []),
    [requestsQuery.data],
  );

  const instances = useMemo(
    () => (Array.isArray(instancesQuery.data?.items) ? instancesQuery.data.items : []),
    [instancesQuery.data],
  );

  const filteredRequests = useMemo(() => {
    const normalizedQuery = debouncedSearch.trim().toLowerCase();
    return requests.filter((request) => {
      if (!matchesFilterTab(request.status, statusTab)) {
        return false;
      }
      if (!normalizedQuery) {
        return true;
      }
      const haystack = [
        request.title,
        request.providerId,
        request.requestedByUsername ?? '',
        request.targetInstanceName ?? '',
        request.note ?? '',
      ]
        .join(' ')
        .toLowerCase();
      return haystack.includes(normalizedQuery);
    });
  }, [requests, statusTab, debouncedSearch]);

  const tabCounts = useMemo(() => {
    const counts: Record<RequestFilterTab, number> = {
      all: requests.length,
      pending: 0,
      active: 0,
      available: 0,
      failed: 0,
      declined: 0,
    };
    for (const request of requests) {
      if (request.status === 'pending') counts.pending += 1;
      else if (ACTIVE_STATUSES.has(request.status)) counts.active += 1;
      else if (request.status === 'available') counts.available += 1;
      else if (request.status === 'failed') counts.failed += 1;
      else if (request.status === 'declined') counts.declined += 1;
    }
    return counts;
  }, [requests]);

  function getTargetOptions(request: MediaRequest): SearchableSelectOption[] {
    const matching = instances.filter((instance) => {
      if (!instance.enabled) {
        return false;
      }
      const allowedTypes = ACQUISITION_MEDIA_TYPES[instance.kind];
      if (!allowedTypes || !allowedTypes.includes(request.mediaType)) {
        return false;
      }
      if (instance.isAdult && !auth.effectiveAllowAdult) {
        return false;
      }
      return true;
    });
    if (matching.length < 2) {
      return [];
    }
    return [
      { value: '', label: 'Default instance' },
      ...matching.map((instance) => ({
        value: instance.id,
        label: instance.name,
        description: instance.kind,
      })),
    ];
  }

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <h1 className="text-2xl font-bold tracking-tight text-white">Requests</h1>

        <button
          type="button"
          onClick={() => void requestsQuery.refetch()}
          className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800"
        >
          <RefreshCw
            className={`h-4 w-4 ${requestsQuery.isFetching ? 'animate-spin' : ''}`}
            aria-hidden="true"
          />
          Refresh
        </button>
      </div>

      <div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
        <div className="scrollbar-thin flex gap-1.5 overflow-x-auto pb-1" role="tablist" aria-label="Request status">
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
            placeholder="Filter requests…"
            aria-label="Filter requests"
            className="w-full rounded-xl border border-slate-700 bg-[#141c2f] py-2 pr-8 pl-9 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          {searchInput ? (
            <button
              type="button"
              onClick={() => setSearchInput('')}
              aria-label="Clear request search"
              className="absolute top-1/2 right-2 -translate-y-1/2 rounded p-1 text-slate-400 hover:text-white"
            >
              <X className="h-3.5 w-3.5" aria-hidden="true" />
            </button>
          ) : null}
        </div>
      </div>

      {requestsQuery.isLoading ? (
        <LoadingState label="Loading requests…" className="py-16" />
      ) : requestsQuery.isError ? (
        <QueryErrorBanner
          error={requestsQuery.error}
          fallbackMessage="Unable to load requests."
          onRetry={() => void requestsQuery.refetch()}
        />
      ) : requests.length === 0 ? (
        <EmptyState
          icon={Inbox}
          title="No requests yet"
          description="Submit a request from Discover to see live progress and fulfillment updates here."
        />
      ) : filteredRequests.length === 0 ? (
        <EmptyState
          icon={Inbox}
          title="No matching requests"
          description="Try another status filter or clear your search query."
          action={
            <button
              type="button"
              onClick={() => {
                setStatusTab('all');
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
          {filteredRequests.map((request) => {
            const isTerminal = TERMINAL_REQUEST_STATUSES.has(request.status);
            const canApproveDecline = isAdmin && request.status === 'pending';
            const isStrandedApproved =
              request.status === 'approved' && !request.fulfillmentInstanceId;
            const canDispatch = isAdmin && isStrandedApproved;
            const canEdit = isAdmin && (request.status === 'pending' || isStrandedApproved);
            const canDelete = isAdmin && isTerminal;
            const canRetry = request.status === 'failed' || request.status === 'declined';
            const canRequestTranslation =
              (!isTerminal || request.status === 'available') &&
              !request.translate &&
              (isAdmin || Boolean(auth.user?.autoApprove) || request.requestedBy === auth.user?.id);
            const showAdultBadge = auth.effectiveAllowAdult && request.isAdult === true;
            const progressValue =
              typeof request.progress === 'number' && !isTerminal
                ? Math.max(0, Math.min(100, Math.round(request.progress)))
                : null;
            const detailPath = `/media/${encodeURIComponent(request.mediaType)}/${encodeURIComponent(request.providerId)}/${encodeURIComponent(request.externalId)}`;
            const timestampLabel = formatTimestamp(request.updatedAt ?? request.createdAt);
            const targetOptions = canApproveDecline || canDispatch ? getTargetOptions(request) : [];
            const selectedTarget = targetSelections[request.id] ?? '';
            const busy =
              actionMutation.isPending ||
              retryMutation.isPending ||
              translateMutation.isPending ||
              editMutation.isPending ||
              deleteMutation.isPending;

            return (
              <div
                key={request.id}
                className="flex flex-col gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 transition hover:border-slate-700/80 md:flex-row md:items-center md:justify-between"
              >
                <div className="flex min-w-0 flex-1 gap-4">
                  <RequestThumbnail request={request} />

                  <div className="min-w-0 flex-1 space-y-1.5">
                    <div className="flex flex-wrap items-center gap-2">
                      <Link
                        to={detailPath}
                        className="truncate text-base font-semibold text-white transition hover:text-sky-300 focus:outline-none focus-visible:underline"
                      >
                        {request.title}
                      </Link>
                      <Badge tone="neutral">{mediaDomainLabel(request.mediaType)}</Badge>
                      {request.is4k ? <Badge tone="sky">4K</Badge> : null}
                      {request.translate ? <Badge tone="amber">Translation</Badge> : null}
                      {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
                      <RequestStatusBadge status={request.status} />
                    </div>

                    <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-slate-400">
                      <span>{request.providerId.toUpperCase()}</span>
                      {request.requestedByUsername ? (
                        <span>By {request.requestedByUsername}</span>
                      ) : null}
                      {request.targetInstanceName ? (
                        <span>Target: {request.targetInstanceName}</span>
                      ) : null}
                      {timestampLabel ? <span>{timestampLabel}</span> : null}
                    </div>

                    {request.note ? (
                      <p className="line-clamp-2 rounded-lg border border-slate-800 bg-[#0b0f19]/60 px-2.5 py-1.5 text-xs text-slate-300">
                        {request.note}
                      </p>
                    ) : null}

                    {request.message ? (
                      <div className="flex flex-wrap items-center gap-2 rounded-lg border border-amber-500/35 bg-amber-950/30 px-2.5 py-1.5 text-xs text-amber-100">
                        <AlertTriangle
                          className="h-3.5 w-3.5 shrink-0 text-amber-300"
                          aria-hidden="true"
                        />
                        <span>{request.message}</span>
                        {canDispatch ? (
                          <Link
                            to="/settings/instances"
                            className="font-semibold text-amber-200 underline underline-offset-2 hover:text-white"
                          >
                            Configure instances
                          </Link>
                        ) : null}
                      </div>
                    ) : null}

                    {request.error && request.status === 'failed' ? (
                      <div className="flex items-start gap-2 rounded-lg border border-rose-500/35 bg-rose-950/30 px-2.5 py-1.5 text-xs text-rose-100">
                        <AlertCircle
                          className="mt-0.5 h-3.5 w-3.5 shrink-0 text-rose-300"
                          aria-hidden="true"
                        />
                        <span>{request.error}</span>
                      </div>
                    ) : null}

                    {progressValue !== null ? (
                      <div className="max-w-sm space-y-1 pt-0.5">
                        <div className="flex justify-between text-[11px] text-slate-400">
                          <span>Progress</span>
                          <span>{progressValue}%</span>
                        </div>
                        <div className="h-1.5 overflow-hidden rounded-full bg-slate-800">
                          <div
                            className="h-full rounded-full bg-sky-500 transition-all"
                            style={{ width: `${progressValue}%` }}
                          />
                        </div>
                      </div>
                    ) : null}
                  </div>
                </div>

                <div className="flex flex-wrap items-center gap-2 md:shrink-0 md:justify-end">
                  {canApproveDecline ? (
                    <>
                      {targetOptions.length > 0 ? (
                        <div className="w-44">
                          <SearchableSelect
                            options={targetOptions}
                            value={selectedTarget}
                            onChange={(nextValue) =>
                              setTargetSelections((previous) => ({
                                ...previous,
                                [request.id]: nextValue,
                              }))
                            }
                            placeholder="Default instance"
                            searchPlaceholder="Filter instances…"
                            ariaLabel={`Target instance for ${request.title}`}
                            compact
                            dropdownAlign="right"
                          />
                        </div>
                      ) : null}
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() =>
                          actionMutation.mutate({
                            id: request.id,
                            action: 'approve',
                            targetInstanceId: selectedTarget || undefined,
                          })
                        }
                        className="inline-flex items-center gap-1.5 rounded-xl bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
                      >
                        <Check className="h-3.5 w-3.5" aria-hidden="true" />
                        Approve
                      </button>
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() => actionMutation.mutate({ id: request.id, action: 'decline' })}
                        className="inline-flex items-center gap-1.5 rounded-xl bg-rose-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-rose-500 disabled:opacity-50"
                      >
                        <X className="h-3.5 w-3.5" aria-hidden="true" />
                        Decline
                      </button>
                    </>
                  ) : null}

                  {canDispatch ? (
                    <>
                      {targetOptions.length > 0 ? (
                        <div className="w-44">
                          <SearchableSelect
                            options={targetOptions}
                            value={selectedTarget}
                            onChange={(nextValue) =>
                              setTargetSelections((previous) => ({
                                ...previous,
                                [request.id]: nextValue,
                              }))
                            }
                            placeholder="Default instance"
                            searchPlaceholder="Filter instances…"
                            ariaLabel={`Target instance for ${request.title}`}
                            compact
                            dropdownAlign="right"
                          />
                        </div>
                      ) : null}
                      <button
                        type="button"
                        disabled={busy}
                        onClick={() =>
                          actionMutation.mutate({
                            id: request.id,
                            action: 'dispatch',
                            targetInstanceId: selectedTarget || undefined,
                          })
                        }
                        className="inline-flex items-center gap-1.5 rounded-xl bg-amber-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-amber-500 disabled:opacity-50"
                      >
                        <Send className="h-3.5 w-3.5" aria-hidden="true" />
                        Dispatch
                      </button>
                    </>
                  ) : null}

                  {canEdit ? (
                    <button
                      type="button"
                      disabled={busy}
                      onClick={() => openEditModal(request as EditableMediaRequest)}
                      className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
                    >
                      <Pencil className="h-3.5 w-3.5" aria-hidden="true" />
                      Edit
                    </button>
                  ) : null}

                  {canRequestTranslation ? (
                    <button
                      type="button"
                      disabled={busy}
                      onClick={() => translateMutation.mutate(request.id)}
                      className="inline-flex items-center gap-1.5 rounded-xl border border-amber-500/40 bg-amber-500/15 px-3 py-1.5 text-xs font-semibold text-amber-200 transition hover:bg-amber-500/25 disabled:opacity-50"
                    >
                      <Languages className="h-3.5 w-3.5" aria-hidden="true" />
                      Request Translation
                    </button>
                  ) : null}

                  {canRetry ? (
                    <button
                      type="button"
                      disabled={busy}
                      onClick={() => retryMutation.mutate(request)}
                      className="inline-flex items-center gap-1.5 rounded-xl border border-sky-500/40 bg-sky-500/15 px-3 py-1.5 text-xs font-semibold text-sky-200 transition hover:bg-sky-500/25 disabled:opacity-50"
                    >
                      <RotateCcw className="h-3.5 w-3.5" aria-hidden="true" />
                      Request Again
                    </button>
                  ) : null}

                  {canDelete ? (
                    <button
                      type="button"
                      disabled={busy}
                      onClick={() => setDeletingRequest(request)}
                      className="inline-flex items-center gap-1.5 rounded-xl border border-rose-500/40 bg-rose-500/15 px-3 py-1.5 text-xs font-semibold text-rose-200 transition hover:bg-rose-500/25 disabled:opacity-50"
                    >
                      <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
                      Delete
                    </button>
                  ) : null}

                  {!isTerminal ? (
                    <button
                      type="button"
                      disabled={busy}
                      onClick={() => actionMutation.mutate({ id: request.id, action: 'cancel' })}
                      className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
                    >
                      <Ban className="h-3.5 w-3.5" aria-hidden="true" />
                      Cancel
                    </button>
                  ) : null}
                </div>
              </div>
            );
          })}
        </div>
      )}

      {editingRequest ? (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/75 p-4 backdrop-blur-sm"
          role="dialog"
          aria-modal="true"
          aria-labelledby="edit-request-title"
        >
          <form
            onSubmit={handleSaveEdit}
            className="w-full max-w-lg space-y-4 rounded-2xl border border-slate-800 bg-[#141c2f] p-6 shadow-2xl"
          >
            <div className="flex items-start justify-between gap-4">
              <div>
                <h2 id="edit-request-title" className="text-lg font-semibold text-white">
                  Edit Request
                </h2>
                <p className="text-xs text-slate-400">{editingRequest.title}</p>
              </div>
              <button
                type="button"
                aria-label="Close edit dialog"
                onClick={() => setEditingRequest(null)}
                className="rounded-lg p-1 text-slate-400 hover:bg-slate-800 hover:text-white"
              >
                <X className="h-4 w-4" aria-hidden="true" />
              </button>
            </div>

            <div className="grid gap-3 sm:grid-cols-2">
              <div className="sm:col-span-2">
                <label
                  htmlFor="edit-target-instance"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Target Instance
                </label>
                <select
                  id="edit-target-instance"
                  value={editTargetInstanceId}
                  onChange={(event) => setEditTargetInstanceId(event.target.value)}
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                >
                  <option value="">Default instance</option>
                  {instances
                    .filter((instance) => {
                      const allowedTypes = ACQUISITION_MEDIA_TYPES[instance.kind];
                      return (
                        instance.enabled &&
                        Boolean(allowedTypes?.includes(editingRequest.mediaType)) &&
                        (!instance.isAdult || auth.effectiveAllowAdult)
                      );
                    })
                    .map((instance) => (
                      <option key={instance.id} value={instance.id}>
                        {instance.name} ({instance.kind})
                      </option>
                    ))}
                </select>
              </div>

              <div>
                <label
                  htmlFor="edit-quality-profile"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Quality Profile ID
                </label>
                <input
                  id="edit-quality-profile"
                  value={editQualityProfileId}
                  onChange={(event) => setEditQualityProfileId(event.target.value)}
                  placeholder="Default profile"
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                />
              </div>

              <div>
                <label
                  htmlFor="edit-root-folder"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Root Folder
                </label>
                <input
                  id="edit-root-folder"
                  value={editRootFolderPath}
                  onChange={(event) => setEditRootFolderPath(event.target.value)}
                  placeholder="Default root folder"
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                />
              </div>

              <div className="sm:col-span-2">
                <label
                  htmlFor="edit-tags"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Tags
                </label>
                <input
                  id="edit-tags"
                  value={editTags}
                  onChange={(event) => setEditTags(event.target.value)}
                  placeholder="vip, remux"
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                />
              </div>

              <div className="sm:col-span-2">
                <label
                  htmlFor="edit-note"
                  className="mb-1 block text-xs font-medium text-slate-300"
                >
                  Note
                </label>
                <textarea
                  id="edit-note"
                  rows={2}
                  value={editNote}
                  onChange={(event) => setEditNote(event.target.value)}
                  className="w-full rounded-xl border border-slate-700 bg-[#0b0f19] px-3 py-2 text-sm text-white placeholder-slate-500 focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
                />
              </div>

              <label className="inline-flex cursor-pointer items-center gap-2 text-sm text-slate-200 sm:col-span-2">
                <input
                  type="checkbox"
                  checked={editTranslate}
                  onChange={(event) => setEditTranslate(event.target.checked)}
                  className="h-4 w-4 rounded border-slate-600 bg-[#0b0f19] accent-sky-500"
                />
                Request translation (KeigoSub)
              </label>
            </div>

            <div className="flex justify-end gap-2 pt-2">
              <button
                type="button"
                onClick={() => setEditingRequest(null)}
                className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
              >
                Cancel
              </button>
              <button
                type="submit"
                disabled={editMutation.isPending}
                className="rounded-xl bg-sky-600 px-4 py-2 text-xs font-semibold text-white hover:bg-sky-500 disabled:opacity-50"
              >
                Save Changes
              </button>
            </div>
          </form>
        </div>
      ) : null}

      {deletingRequest ? (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/75 p-4 backdrop-blur-sm"
          role="dialog"
          aria-modal="true"
          aria-labelledby="delete-request-title"
        >
          <div className="w-full max-w-md space-y-4 rounded-2xl border border-slate-800 bg-[#141c2f] p-6 shadow-2xl">
            <h2 id="delete-request-title" className="text-lg font-semibold text-white">
              Delete request?
            </h2>
            <p className="text-sm text-slate-300">
              Remove <span className="font-semibold text-white">{deletingRequest.title}</span> from
              the request history? Quota usage history is preserved.
            </p>
            <div className="flex justify-end gap-2">
              <button
                type="button"
                onClick={() => setDeletingRequest(null)}
                className="rounded-xl border border-slate-700 bg-slate-900/70 px-4 py-2 text-xs font-semibold text-slate-200 hover:bg-slate-800"
              >
                Keep
              </button>
              <button
                type="button"
                disabled={deleteMutation.isPending}
                onClick={() => deleteMutation.mutate(deletingRequest.id)}
                className="rounded-xl bg-rose-600 px-4 py-2 text-xs font-semibold text-white hover:bg-rose-500 disabled:opacity-50"
              >
                Confirm Delete
              </button>
            </div>
          </div>
        </div>
      ) : null}
    </div>
  );
}
