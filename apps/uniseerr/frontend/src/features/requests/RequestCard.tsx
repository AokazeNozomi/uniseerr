import {
  AlertCircle,
  AlertTriangle,
  Ban,
  Check,
  Languages,
  Pencil,
  RotateCcw,
  Send,
  Trash2,
  X,
} from 'lucide-react';
import { useState } from 'react';
import { Link } from 'react-router-dom';
import {
  formatTimestamp,
  SearchableSelect,
  type SearchableSelectOption,
} from '@uniseerr/arr-ui/primitives';
import {
  buildMediaDetailPath,
  mediaDomainLabel,
  safeCoverUrl,
  TERMINAL_REQUEST_STATUSES,
  type MediaRequest,
} from '../../core/api/types';
import { Badge, RequestStatusBadge } from '../../core/ui/Badge';
import { DomainIcon } from '../../core/ui/DomainIcon';

function RequestThumbnail({ request }: { request: MediaRequest }) {
  const [imageFailed, setImageFailed] = useState(false);
  const coverSrc = safeCoverUrl(request);
  const detailPath = buildMediaDetailPath(request);

  return (
    <Link
      to={detailPath}
      className="relative h-24 w-16 shrink-0 overflow-hidden rounded-xl border border-slate-800 bg-slate-900 transition hover:border-sky-400/60 focus:outline-none focus-visible:ring-2 focus-visible:ring-sky-400"
      aria-label={`View ${request.title}`}
    >
      {imageFailed ? (
        <div className="flex h-full w-full items-center justify-center bg-gradient-to-br from-slate-800/90 to-[#0b0f19]">
          <DomainIcon mediaType={request.mediaType} className="h-5 w-5 text-slate-500" />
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

function TargetInstancePicker({
  requestTitle,
  options,
  value,
  onChange,
}: {
  requestTitle: string;
  options: SearchableSelectOption[];
  value: string;
  onChange: (nextValue: string) => void;
}) {
  if (options.length === 0) {
    return null;
  }
  return (
    <div className="w-44">
      <SearchableSelect
        options={options}
        value={value}
        onChange={onChange}
        placeholder="Default instance"
        searchPlaceholder="Filter instances…"
        ariaLabel={`Target instance for ${requestTitle}`}
        compact
        dropdownAlign="right"
      />
    </div>
  );
}

export function RequestCard({
  request,
  isAdmin,
  currentUserId,
  currentUserAutoApprove,
  effectiveAllowAdult,
  targetOptions,
  selectedTarget,
  busy,
  onTargetChange,
  onAction,
  onEdit,
  onTranslate,
  onRetry,
  onDelete,
}: {
  request: MediaRequest;
  isAdmin: boolean;
  currentUserId?: string;
  currentUserAutoApprove: boolean;
  effectiveAllowAdult: boolean;
  targetOptions: SearchableSelectOption[];
  selectedTarget: string;
  busy: boolean;
  onTargetChange: (nextValue: string) => void;
  onAction: (action: 'approve' | 'decline' | 'cancel' | 'dispatch', targetInstanceId?: string) => void;
  onEdit: () => void;
  onTranslate: () => void;
  onRetry: () => void;
  onDelete: () => void;
}) {
  const isTerminal = TERMINAL_REQUEST_STATUSES.has(request.status);
  const canApproveDecline = isAdmin && request.status === 'pending';
  const isStrandedApproved = request.status === 'approved' && !request.fulfillmentInstanceId;
  const canDispatch = isAdmin && isStrandedApproved;
  const canEdit = isAdmin && (request.status === 'pending' || isStrandedApproved);
  const canDelete = isAdmin && isTerminal;
  const canRetry = request.status === 'failed' || request.status === 'declined';
  const canRequestTranslation =
    (!isTerminal || request.status === 'available') &&
    !request.translate &&
    (isAdmin || currentUserAutoApprove || request.requestedBy === currentUserId);
  const showAdultBadge = effectiveAllowAdult && request.isAdult === true;
  const progressValue =
    typeof request.progress === 'number' && !isTerminal
      ? Math.max(0, Math.min(100, Math.round(request.progress)))
      : null;
  const detailPath = buildMediaDetailPath(request);
  const timestampLabel = formatTimestamp(request.updatedAt ?? request.createdAt);

  return (
    <div className="flex flex-col gap-4 rounded-2xl border border-slate-800/90 bg-[#141c2f] p-4 transition hover:border-slate-700/80 md:flex-row md:items-center md:justify-between">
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
            {request.requestedByUsername ? <span>By {request.requestedByUsername}</span> : null}
            {request.targetInstanceName ? <span>Target: {request.targetInstanceName}</span> : null}
            {timestampLabel ? <span>{timestampLabel}</span> : null}
          </div>

          {request.note ? (
            <p className="line-clamp-2 rounded-lg border border-slate-800 bg-[#0b0f19]/60 px-2.5 py-1.5 text-xs text-slate-300">
              {request.note}
            </p>
          ) : null}

          {request.message ? (
            <div className="flex flex-wrap items-center gap-2 rounded-lg border border-amber-500/35 bg-amber-950/30 px-2.5 py-1.5 text-xs text-amber-100">
              <AlertTriangle className="h-3.5 w-3.5 shrink-0 text-amber-300" aria-hidden="true" />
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
            <TargetInstancePicker
              requestTitle={request.title}
              options={targetOptions}
              value={selectedTarget}
              onChange={onTargetChange}
            />
            <button
              type="button"
              disabled={busy}
              onClick={() => onAction('approve', selectedTarget || undefined)}
              className="inline-flex items-center gap-1.5 rounded-xl bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-emerald-500 disabled:opacity-50"
            >
              <Check className="h-3.5 w-3.5" aria-hidden="true" />
              Approve
            </button>
            <button
              type="button"
              disabled={busy}
              onClick={() => onAction('decline')}
              className="inline-flex items-center gap-1.5 rounded-xl bg-rose-600 px-3 py-1.5 text-xs font-semibold text-white transition hover:bg-rose-500 disabled:opacity-50"
            >
              <X className="h-3.5 w-3.5" aria-hidden="true" />
              Decline
            </button>
          </>
        ) : null}

        {canDispatch ? (
          <>
            <TargetInstancePicker
              requestTitle={request.title}
              options={targetOptions}
              value={selectedTarget}
              onChange={onTargetChange}
            />
            <button
              type="button"
              disabled={busy}
              onClick={() => onAction('dispatch', selectedTarget || undefined)}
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
            onClick={onEdit}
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
            onClick={onTranslate}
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
            onClick={onRetry}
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
            onClick={onDelete}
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
            onClick={() => onAction('cancel')}
            className="inline-flex items-center gap-1.5 rounded-xl border border-slate-700 bg-slate-900/70 px-3 py-1.5 text-xs font-medium text-slate-200 transition hover:bg-slate-800 disabled:opacity-50"
          >
            <Ban className="h-3.5 w-3.5" aria-hidden="true" />
            Cancel
          </button>
        ) : null}
      </div>
    </div>
  );
}
