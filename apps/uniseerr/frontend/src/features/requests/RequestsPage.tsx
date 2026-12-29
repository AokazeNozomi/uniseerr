import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ConfirmDialog,
  useBusyIds,
  useDebouncedValue,
  useToast,
  type SearchableSelectOption,
} from '@uniseerr/arr-ui/primitives';
import { Inbox, RefreshCw, Search, X } from 'lucide-react';
import { useEffect, useMemo, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { useAuth } from '../../app/AuthGate';
import { ApiError } from '../../core/api/client';
import { listInstances } from '../../core/api/instances';
import { invalidateRequestMutation } from '../../core/api/invalidate';
import { queryKeys } from '../../core/api/queryKeys';
import {
  createRequest,
  deleteRequest,
  listRequests,
  performRequestAction,
  requestExistingTranslation,
  updateRequest,
} from '../../core/api/requests';
import {
  DEFAULT_LIST_PAGE_LIMIT,
  TERMINAL_REQUEST_STATUSES,
  type MediaRequest,
  type RequestStatus,
} from '../../core/api/types';
import { EmptyState } from '../../core/ui/EmptyState';
import { LoadingState } from '../../core/ui/LoadingState';
import { PaginationBar } from '../../core/ui/PaginationBar';
import { QueryErrorBanner } from '../../core/ui/QueryErrorBanner';
import { ACQUISITION_MEDIA_TYPES, EditRequestModal } from './EditRequestModal';
import { RequestCard } from './RequestCard';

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

const POLL_INTERVAL_MS = 3000;

function parsePositivePage(raw: string | null): number {
  const parsed = raw ? Number.parseInt(raw, 10) : 1;
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 1;
}

function parseStatusTab(raw: string | null): RequestFilterTab {
  if (
    raw === 'pending' ||
    raw === 'active' ||
    raw === 'available' ||
    raw === 'failed' ||
    raw === 'declined'
  ) {
    return raw;
  }
  return 'all';
}

export function RequestsPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const queryClient = useQueryClient();
  const { pushToast } = useToast();
  const [searchParams, setSearchParams] = useSearchParams();
  const busy = useBusyIds();

  const statusTab = parseStatusTab(searchParams.get('status'));
  const page = parsePositivePage(searchParams.get('page'));
  const limit = DEFAULT_LIST_PAGE_LIMIT;
  const offset = (page - 1) * limit;
  const serverStatus = statusTab === 'all' ? undefined : statusTab;
  const urlQuery = searchParams.get('q') ?? '';
  const [searchInput, setSearchInput] = useState(urlQuery);
  const debouncedSearch = useDebouncedValue(searchInput, 150);
  const effectiveSearch = searchInput.length === 0 ? '' : debouncedSearch;
  const serverQuery = effectiveSearch.trim() || undefined;
  const effectiveOffset = (serverQuery ?? '') !== urlQuery.trim() ? 0 : offset;

  const [targetSelections, setTargetSelections] = useState<Record<string, string>>({});
  const [editingRequest, setEditingRequest] = useState<MediaRequest | null>(null);
  const [deletingRequest, setDeletingRequest] = useState<MediaRequest | null>(null);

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

  const requestsQuery = useQuery({
    queryKey: queryKeys.requestsPage({
      status: serverStatus,
      query: serverQuery,
      limit,
      offset: effectiveOffset,
    }),
    queryFn: ({ signal }) =>
      listRequests({ status: serverStatus, query: serverQuery, limit, offset: effectiveOffset }, signal),
    refetchIntervalInBackground: false,
    refetchInterval: (query) => {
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
    queryKey: queryKeys.adminInstances,
    enabled: isAdmin,
    retry: false,
    queryFn: ({ signal }) => listInstances(signal),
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
    }) => performRequestAction(id, action, targetInstanceId),
    onMutate: ({ id }) => {
      busy.addBusyId(id);
    },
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
      await invalidateRequestMutation(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Request action failed.', 'error');
    },
    onSettled: (_data, _error, variables) => {
      busy.removeBusyId(variables.id);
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
        translate: Boolean(request.translate),
      };
      if (request.coverUrl) {
        payload.coverUrl = request.coverUrl;
      }
      if (request.sourceUrl) {
        payload.sourceUrl = request.sourceUrl;
      }
      if (typeof request.is4k === 'boolean') {
        payload.is4k = request.is4k;
      }
      if (request.monitorType) {
        payload.monitorType = request.monitorType;
      }
      if (Array.isArray(request.seasons) && request.seasons.length > 0) {
        payload.seasons = request.seasons;
      }
      if (request.externalIds && Object.keys(request.externalIds).length > 0) {
        payload.externalIds = request.externalIds;
      }
      if (request.note) {
        payload.note = request.note;
      }
      return createRequest(payload);
    },
    onMutate: (request) => {
      busy.addBusyId(request.id);
    },
    onSuccess: async () => {
      pushToast('Request submitted again', 'success');
      await invalidateRequestMutation(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to submit request again.',
        'error',
      );
    },
    onSettled: (_data, _error, request) => {
      busy.removeBusyId(request.id);
    },
  });

  const translateMutation = useMutation({
    mutationFn: (id: string) => requestExistingTranslation(id),
    onMutate: (id) => {
      busy.addBusyId(id);
    },
    onSuccess: async () => {
      pushToast('Translation requested', 'success');
      await invalidateRequestMutation(queryClient);
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Unable to request translation.',
        'error',
      );
    },
    onSettled: (_data, _error, id) => {
      busy.removeBusyId(id);
    },
  });

  const editMutation = useMutation({
    mutationFn: ({ id, payload }: { id: string; payload: Record<string, unknown> }) =>
      updateRequest(id, payload),
    onMutate: ({ id }) => {
      busy.addBusyId(id);
    },
    onSuccess: async () => {
      pushToast('Request updated', 'success');
      setEditingRequest(null);
      await invalidateRequestMutation(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to update request.', 'error');
    },
    onSettled: (_data, _error, variables) => {
      busy.removeBusyId(variables.id);
    },
  });

  const deleteMutation = useMutation({
    mutationFn: (id: string) => deleteRequest(id),
    onMutate: (id) => {
      busy.addBusyId(id);
    },
    onSuccess: async () => {
      pushToast('Request deleted', 'success');
      setDeletingRequest(null);
      await invalidateRequestMutation(queryClient);
    },
    onError: (error) => {
      pushToast(error instanceof ApiError ? error.message : 'Unable to delete request.', 'error');
    },
    onSettled: (_data, _error, id) => {
      busy.removeBusyId(id);
    },
  });

  function setStatusTab(nextTab: RequestFilterTab) {
    const next = new URLSearchParams(searchParams);
    next.delete('page');
    if (nextTab === 'all') {
      next.delete('status');
    } else {
      next.set('status', nextTab);
    }
    setSearchParams(next, { replace: true });
  }

  function setPage(nextPage: number) {
    const next = new URLSearchParams(searchParams);
    if (nextPage <= 1) {
      next.delete('page');
    } else {
      next.set('page', String(nextPage));
    }
    setSearchParams(next, { replace: true });
  }

  function clearFilters() {
    setSearchInput('');
    setSearchParams(new URLSearchParams(), { replace: true });
  }

  const requests = useMemo(
    () => (Array.isArray(requestsQuery.data?.items) ? requestsQuery.data.items : []),
    [requestsQuery.data],
  );
  const total = requestsQuery.data?.total ?? requests.length;
  const hasMore = Boolean(requestsQuery.data?.hasMore);

  const instances = useMemo(
    () => (Array.isArray(instancesQuery.data?.items) ? instancesQuery.data.items : []),
    [instancesQuery.data],
  );

  const isFiltered = statusTab !== 'all' || Boolean(serverQuery);

  const tabCounts = useMemo<Record<RequestFilterTab, number> | null>(() => {
    if (isFiltered || hasMore || page > 1) {
      return null;
    }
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
  }, [requests, isFiltered, hasMore, page]);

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
        <div
          className="scrollbar-thin flex gap-1.5 overflow-x-auto pb-1"
          role="tablist"
          aria-label="Request status"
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
                onClick={() => setStatusTab(tab.id)}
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
            placeholder="Filter requests…"
            aria-label="Filter requests"
            className="w-full rounded-xl border border-slate-700 bg-[#141c2f] py-2 pr-8 pl-9 text-sm text-white placeholder-slate-400 transition focus:border-sky-500 focus:outline-none focus:ring-2 focus:ring-sky-500/30"
          />
          {searchInput ? (
            <button
              type="button"
              onClick={() => {
                setSearchInput('');
                const next = new URLSearchParams(searchParams);
                next.delete('q');
                next.delete('page');
                setSearchParams(next, { replace: true });
              }}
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
      ) : requests.length === 0 && effectiveOffset === 0 ? (
        <EmptyState
          icon={Inbox}
          title={isFiltered ? 'No matching requests' : 'No requests yet'}
          description={
            isFiltered
              ? 'Try another status filter or clear your search query.'
              : 'Submit a request from Discover to see live progress and fulfillment updates here.'
          }
          action={
            isFiltered ? (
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
        <div className="space-y-4">
          {requests.length === 0 ? (
            <EmptyState
              icon={Inbox}
              title="No requests on this page"
              description="Use Previous to return to an earlier page."
            />
          ) : (
            <div className="space-y-3">
              {requests.map((request) => {
                const canApproveDecline = isAdmin && request.status === 'pending';
                const isStrandedApproved =
                  request.status === 'approved' && !request.fulfillmentInstanceId;
                const canDispatch = isAdmin && isStrandedApproved;
                return (
                  <RequestCard
                    key={request.id}
                    request={request}
                    isAdmin={isAdmin}
                    currentUserId={auth.user?.id}
                    currentUserAutoApprove={Boolean(auth.user?.autoApprove)}
                    effectiveAllowAdult={auth.effectiveAllowAdult}
                    targetOptions={canApproveDecline || canDispatch ? getTargetOptions(request) : []}
                    selectedTarget={targetSelections[request.id] ?? ''}
                    busy={busy.isBusy(request.id)}
                    onTargetChange={(nextValue) =>
                      setTargetSelections((previous) => ({
                        ...previous,
                        [request.id]: nextValue,
                      }))
                    }
                    onAction={(action, targetInstanceId) =>
                      actionMutation.mutate({ id: request.id, action, targetInstanceId })
                    }
                    onEdit={() => setEditingRequest(request)}
                    onTranslate={() => translateMutation.mutate(request.id)}
                    onRetry={() => retryMutation.mutate(request)}
                    onDelete={() => setDeletingRequest(request)}
                  />
                );
              })}
            </div>
          )}

          <PaginationBar
            offset={effectiveOffset}
            limit={limit}
            total={total}
            itemCount={requests.length}
            hasMore={hasMore}
            isFetching={requestsQuery.isFetching}
            onPageChange={setPage}
          />
        </div>
      )}

      {editingRequest ? (
        <EditRequestModal
          key={editingRequest.id}
          request={editingRequest}
          instances={instances}
          effectiveAllowAdult={auth.effectiveAllowAdult}
          isPending={editMutation.isPending}
          onClose={() => setEditingRequest(null)}
          onSave={(id, payload) => editMutation.mutate({ id, payload })}
        />
      ) : null}

      <ConfirmDialog
        open={deletingRequest !== null}
        title="Delete request?"
        description={
          deletingRequest ? (
            <>
              Remove <span className="font-semibold text-white">{deletingRequest.title}</span> from
              the request history? Quota usage history is preserved.
            </>
          ) : null
        }
        confirmLabel="Confirm Delete"
        cancelLabel="Keep"
        tone="danger"
        busy={deleteMutation.isPending}
        onCancel={() => setDeletingRequest(null)}
        onConfirm={() => {
          if (deletingRequest) {
            deleteMutation.mutate(deletingRequest.id);
          }
        }}
      />
    </div>
  );
}
