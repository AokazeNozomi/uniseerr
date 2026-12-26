import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { AlertTriangle, Ban, Check, Inbox, Loader2, RefreshCw, X } from 'lucide-react';
import { useAuth } from '../../app/AuthGate';
import { apiFetch, ApiError } from '../../core/api/client';
import {
  mediaDomainLabel,
  TERMINAL_REQUEST_STATUSES,
  type MediaRequest,
} from '../../core/api/types';
import { Badge, RequestStatusBadge } from '../../core/ui/Badge';
import { EmptyState } from '../../core/ui/EmptyState';
import { useToast } from '../../core/ui/ToastProvider';

export function RequestsPage() {
  const auth = useAuth();
  const isAdmin = auth.user?.role === 'admin';
  const queryClient = useQueryClient();
  const { pushToast } = useToast();

  const requestsQuery = useQuery({
    queryKey: ['requests'],
    queryFn: () => apiFetch<{ items: MediaRequest[] }>('/api/v1/requests'),
  });

  const actionMutation = useMutation({
    mutationFn: ({ id, action }: { id: string; action: 'approve' | 'decline' | 'cancel' }) =>
      apiFetch(`/api/v1/requests/${encodeURIComponent(id)}/${action}`, {
        method: 'POST',
      }),
    onSuccess: async (_data, variables) => {
      const label =
        variables.action === 'approve'
          ? 'approved'
          : variables.action === 'decline'
            ? 'declined'
            : 'cancelled';
      pushToast(`Request ${label}`, 'success');
      await queryClient.invalidateQueries({ queryKey: ['requests'] });
    },
    onError: (error) => {
      pushToast(
        error instanceof ApiError ? error.message : 'Request action failed.',
        'error',
      );
    },
  });

  const requests = requestsQuery.data?.items ?? [];

  return (
    <div className="space-y-6">
      <div className="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 className="text-2xl font-bold tracking-tight text-white">Requests</h1>
          <p className="mt-1 text-sm text-slate-400">
            Track status, progress, and approvals across connected *arr and fulfillment instances.
          </p>
        </div>

        <button
          type="button"
          onClick={() => void requestsQuery.refetch()}
          className="inline-flex items-center gap-2 rounded-xl border border-slate-700 bg-[#141c2f] px-3.5 py-2 text-sm font-medium text-slate-200 transition hover:bg-slate-800"
        >
          <RefreshCw className={`h-4 w-4 ${requestsQuery.isFetching ? 'animate-spin' : ''}`} />
          Refresh
        </button>
      </div>

      {requestsQuery.isLoading ? (
        <div className="flex items-center justify-center py-16 text-slate-400">
          <Loader2 className="mr-2 h-5 w-5 animate-spin text-indigo-400" />
          Loading requests…
        </div>
      ) : requestsQuery.isError ? (
        <div
          role="alert"
          className="flex flex-col items-center gap-3 rounded-2xl border border-rose-500/40 bg-rose-950/30 p-8 text-center"
        >
          <AlertTriangle className="h-8 w-8 text-rose-400" />
          <p className="text-sm text-rose-100">
            {requestsQuery.error instanceof ApiError
              ? requestsQuery.error.message
              : 'Unable to load requests.'}
          </p>
          <button
            type="button"
            onClick={() => void requestsQuery.refetch()}
            className="rounded-xl bg-indigo-600 px-4 py-2 text-xs font-semibold text-white hover:bg-indigo-500"
          >
            Retry
          </button>
        </div>
      ) : requests.length === 0 ? (
        <EmptyState
          icon={Inbox}
          title="No requests yet"
          description="Submit a request from Discover to see live progress and fulfillment updates here."
        />
      ) : (
        <div className="space-y-3">
          {requests.map((request) => {
            const isTerminal = TERMINAL_REQUEST_STATUSES.has(request.status);
            const canApproveDecline = isAdmin && request.status === 'pending';
            const showAdultBadge = auth.effectiveAllowAdult && request.isAdult === true;
            const progressValue =
              typeof request.progress === 'number'
                ? Math.max(0, Math.min(100, Math.round(request.progress)))
                : null;

            return (
              <div
                key={request.id}
                className="flex flex-col gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 sm:flex-row sm:items-center sm:justify-between"
              >
                <div className="min-w-0 flex-1 space-y-2">
                  <div className="flex flex-wrap items-center gap-2">
                    <h2 className="truncate text-base font-semibold text-white">{request.title}</h2>
                    <Badge tone="neutral">{mediaDomainLabel(request.mediaType)}</Badge>
                    {showAdultBadge ? <Badge tone="rose">18+</Badge> : null}
                    <RequestStatusBadge status={request.status} />
                  </div>

                  <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-slate-400">
                    <span>Provider: {request.providerId.toUpperCase()}</span>
                    {request.requestedByUsername ? (
                      <span>Requested by {request.requestedByUsername}</span>
                    ) : null}
                    {request.targetInstanceName ? <span>Target: {request.targetInstanceName}</span> : null}
                    {request.releaseTitle ? <span className="truncate">Release: {request.releaseTitle}</span> : null}
                  </div>

                  {progressValue !== null ? (
                    <div className="max-w-sm space-y-1">
                      <div className="flex justify-between text-[11px] text-slate-400">
                        <span>Progress</span>
                        <span>{progressValue}%</span>
                      </div>
                      <div className="h-1.5 overflow-hidden rounded-full bg-slate-800">
                        <div
                          className="h-full rounded-full bg-indigo-500 transition-all"
                          style={{ width: `${progressValue}%` }}
                        />
                      </div>
                    </div>
                  ) : null}
                </div>

                <div className="flex flex-wrap items-center gap-2">
                  {canApproveDecline ? (
                    <>
                      <button
                        type="button"
                        disabled={actionMutation.isPending}
                        onClick={() => actionMutation.mutate({ id: request.id, action: 'approve' })}
                        className="inline-flex items-center gap-1.5 rounded-xl bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
                      >
                        <Check className="h-3.5 w-3.5" />
                        Approve
                      </button>
                      <button
                        type="button"
                        disabled={actionMutation.isPending}
                        onClick={() => actionMutation.mutate({ id: request.id, action: 'decline' })}
                        className="inline-flex items-center gap-1.5 rounded-xl bg-rose-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-rose-500 disabled:opacity-50"
                      >
                        <X className="h-3.5 w-3.5" />
                        Decline
                      </button>
                    </>
                  ) : null}

                  <button
                    type="button"
                    disabled={isTerminal || actionMutation.isPending}
                    onClick={() => actionMutation.mutate({ id: request.id, action: 'cancel' })}
                    className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:cursor-not-allowed disabled:opacity-40"
                  >
                    <Ban className="h-3.5 w-3.5" />
                    Cancel
                  </button>
                </div>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
